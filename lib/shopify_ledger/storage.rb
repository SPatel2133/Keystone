require "sqlite3"
require "timeout"
require_relative "log"

module ShopifyLedger
  class Storage
    LEGACY_TABLES = {
      "inbox" => <<~SQL.chomp,
        CREATE TABLE inbox (
          id INTEGER PRIMARY KEY,
          shop TEXT NOT NULL,
          webhook_id TEXT NOT NULL,
          topic TEXT NOT NULL,
          order_id TEXT NOT NULL,
          processed INTEGER NOT NULL DEFAULT 0 CHECK (processed IN (0, 1)),
          attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
          next_attempt_at INTEGER NOT NULL DEFAULT 0,
          last_error TEXT,
          UNIQUE (shop, webhook_id)
        )
      SQL
      "transactions" => <<~SQL.chomp,
        CREATE TABLE transactions (
          shop TEXT NOT NULL,
          transaction_id TEXT NOT NULL,
          order_id TEXT NOT NULL,
          currency TEXT NOT NULL,
          kind TEXT NOT NULL CHECK (kind IN ('SALE', 'CAPTURE', 'REFUND')),
          amount TEXT NOT NULL CHECK (typeof(amount) = 'text'),
          PRIMARY KEY (shop, transaction_id)
        )
      SQL
      "checkpoints" => <<~SQL.chomp,
        CREATE TABLE checkpoints (
          shop TEXT PRIMARY KEY NOT NULL,
          synced_through TEXT NOT NULL
        )
      SQL
    }.freeze
    STARTS_TABLE = <<~SQL.chomp.freeze
      CREATE TABLE reconciliation_starts (
        shop TEXT PRIMARY KEY NOT NULL,
        window_start TEXT NOT NULL
      )
    SQL
    OPERATIONS = [
      "ALTER TABLE inbox ADD COLUMN received_at INTEGER",
      "ALTER TABLE inbox ADD COLUMN last_attempt_at INTEGER",
      "ALTER TABLE inbox ADD COLUMN processed_at INTEGER",
      "ALTER TABLE inbox ADD COLUMN parked_at INTEGER",
      "ALTER TABLE inbox ADD COLUMN requeues INTEGER NOT NULL DEFAULT 0 CHECK (requeues >= 0)",
      "ALTER TABLE inbox ADD COLUMN claimed_by INTEGER",
      "ALTER TABLE inbox ADD COLUMN claimed_until INTEGER",
      "ALTER TABLE transactions ADD COLUMN recorded_at INTEGER",
      "ALTER TABLE transactions ADD COLUMN source TEXT",
      <<~SQL.chomp,
        CREATE TABLE reconciliation_runs (
          id INTEGER PRIMARY KEY,
          shop TEXT NOT NULL,
          window_start TEXT NOT NULL,
          window_end TEXT NOT NULL,
          status TEXT NOT NULL CHECK (status IN ('running', 'failed', 'completed')),
          started_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL,
          finished_at INTEGER,
          attempts INTEGER NOT NULL DEFAULT 1 CHECK (attempts >= 1),
          pages INTEGER NOT NULL DEFAULT 0 CHECK (pages >= 0),
          orders INTEGER NOT NULL DEFAULT 0 CHECK (orders >= 0),
          cursor TEXT,
          last_error TEXT
        )
      SQL
      "CREATE UNIQUE INDEX one_open_run_per_shop ON reconciliation_runs (shop) WHERE status <> 'completed'",
      "CREATE INDEX inbox_by_shop ON inbox (shop, processed, parked_at)",
    # Worker selection must not scan parked or processed history.
    "CREATE INDEX inbox_eligible ON inbox (id, next_attempt_at) WHERE processed = 0 AND parked_at IS NULL",
      "CREATE INDEX transactions_by_shop_order ON transactions (shop, order_id)"
    ].freeze
    # Every transaction Shopify reports, with its latest status. Only SUCCESS
    # sales, captures and refunds move money, and those also go to transactions.
    PAYMENT_DOMAIN = [
      "ALTER TABLE transactions ADD COLUMN presentment_currency TEXT",
      "ALTER TABLE transactions ADD COLUMN presentment_amount TEXT",
      "ALTER TABLE transactions ADD COLUMN parent_transaction_id TEXT",
      <<~SQL.chomp,
        CREATE TABLE payment_events (
          shop TEXT NOT NULL,
          transaction_id TEXT NOT NULL,
          order_id TEXT NOT NULL,
          kind TEXT NOT NULL,
          status TEXT NOT NULL,
          currency TEXT NOT NULL,
          amount TEXT NOT NULL,
          presentment_currency TEXT NOT NULL,
          presentment_amount TEXT NOT NULL,
          parent_transaction_id TEXT,
          first_seen_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL,
          PRIMARY KEY (shop, transaction_id)
        )
      SQL
      "CREATE INDEX payment_events_by_shop_order ON payment_events (shop, order_id)"
    ].freeze
    # Each step upgrades the catalog left by the previous one. A new database
    # runs every step, so fresh and upgraded files share one table definition.
    MIGRATIONS = [
      [*LEGACY_TABLES.values,
       "CREATE INDEX inbox_ready ON inbox (processed, next_attempt_at, id)",
       "CREATE INDEX transactions_by_shop_currency ON transactions (shop, currency)"],
      [STARTS_TABLE],
      OPERATIONS,
      PAYMENT_DOMAIN
    ].freeze

    # Lookups that must not slow down as delivery history grows. Table
    # definitions identify a schema version; these are only added when missing.
    INDEXES = {
      # Finding an order's other deliveries, once per processed delivery.
      "inbox_by_shop_order" => "CREATE INDEX IF NOT EXISTS inbox_by_shop_order ON inbox (shop, order_id)",
      # Each shop's oldest unfinished delivery, for fair worker selection.
      "inbox_unfinished_by_shop" => <<~SQL.chomp,
        CREATE INDEX IF NOT EXISTS inbox_unfinished_by_shop ON inbox (shop, id, next_attempt_at)
        WHERE processed = 0 AND parked_at IS NULL
      SQL
      # Claims left by workers that died, without reading the whole backlog.
      "inbox_claimed" => "CREATE INDEX IF NOT EXISTS inbox_claimed ON inbox (id) WHERE claimed_by IS NOT NULL"
    }.freeze

    def self.catalogs
      @catalogs ||= begin
        db = SQLite3::Database.new(":memory:")
        [{}] + MIGRATIONS.map do |statements|
          statements.each { |statement| db.execute(statement) }
          catalog(db).freeze
        end
      ensure
        db&.close
      end.freeze
    end

    def self.catalog(db)
      db.execute(<<~SQL).to_h
        SELECT name, sql FROM sqlite_master
        WHERE type IN ('table', 'view') AND name NOT GLOB 'sqlite_*'
      SQL
    end

    def self.current?(db)
      return false unless catalog(db) == catalogs.last

      names = db.execute("SELECT name FROM sqlite_master WHERE type = 'index'").flatten
      (INDEXES.keys - names).empty?
    end

    # Webhooks keep the short default so a locked file returns 503 well within
    # Shopify's delivery timeout; background workers can afford to wait.
    def initialize(path, busy_timeout: 250)
      @path = path
      @busy_timeout = busy_timeout
    end

    def connect
      db = open
      yield db
    ensure
      db&.close
    end

    # The caller closes this connection. Closing the last connection to a file
    # folds the write-ahead log back in, so a busy process keeps one open.
    def open
      return open_read_only if File.exist?(@path) && !(File.writable?(@path) && File.writable?(File.dirname(@path)))

      db = SQLite3::Database.new(@path)
      # Unlike busy_timeout, this lets Ruby's other threads run while it waits.
      db.busy_handler_timeout = @busy_timeout
      prepare_schema(db) unless self.class.current?(db)
      self.class.make_durable(db)
      db
    rescue StandardError
      db&.close
      raise
    end

    # A backup on read-only storage, or a monitoring user without write access.
    # Nothing is upgraded or switched, and any write raises.
    def open_read_only
      db = SQLite3::Database.new(@path, readonly: true)
      db.busy_handler_timeout = @busy_timeout
      raise ArgumentError, "incompatible Shopify ledger schema" unless self.class.catalog(db) == self.class.catalogs.last

      db
    rescue SQLite3::CantOpenException, SQLite3::ReadOnlyException
      db&.close
      raise ArgumentError, "this ledger is in a read-only folder and SQLite needs to write beside it; read a backup instead"
    rescue StandardError
      db&.close
      raise
    end
    private :open_read_only

    # The ledger was replaced while a process had it open, and the old file's
    # write-ahead log is still beside the new one. SQLite would replay that log
    # over whatever was restored.
    class Replaced < StandardError
      def initialize
        super("the ledger file was replaced while in use; stop every process and use bin/shopify-restore")
      end
    end

    # Changes when another file is put at this path, such as a restored backup.
    def identity(suffix = "")
      stat = File.stat("#{@path}#{suffix}")
      [stat.dev, stat.ino]
    rescue Errno::ENOENT
      nil
    end

    # Write-ahead logging flushes the disk once per commit, where a rollback
    # journal needs several flushes. The flush must be requested: this SQLite
    # build defaults write-ahead logs to synchronous = NORMAL, which skips it,
    # so a power cut could drop deliveries that were already acknowledged.
    def self.make_durable(db)
      begin
        db.get_first_value("PRAGMA journal_mode = WAL") unless db.get_first_value("PRAGMA journal_mode") == "wal"
      rescue SQLite3::BusyException
        nil # In use elsewhere. The rollback journal is as safe; a later open switches.
      end
      db.execute("PRAGMA synchronous = FULL")
      # macOS fsync leaves data in the drive cache; these flush it. No effect on Linux.
      db.execute("PRAGMA fullfsync = ON")
      db.execute("PRAGMA checkpoint_fullfsync = ON")
    end

    private

    def prepare_schema(db)
      # A concurrent process may have initialized or upgraded the file meanwhile.
      # DDL is transactional in SQLite, so a failed upgrade leaves the prior version.
      self.class.transaction(db) do
        version = self.class.catalogs.index(self.class.catalog(db))
        raise ArgumentError, "incompatible Shopify ledger schema" unless version

        [*MIGRATIONS.drop(version).flatten, *INDEXES.values].each { |statement| db.execute(statement) }
      end
    end

    # The SQLite side of the store interface that Reconciliation and Status use;
    # Postgres::Store is the other side.
    Store = Struct.new(:path) do
      # Only webhooks need a fast answer; everything that uses a store can wait.
      def connect(&block) = Storage.new(path, busy_timeout: 5000).connect(&block)
      def transaction(db, &block) = Storage.transaction(db, &block)
      # Whether SQLite refused the data itself, not the moment.
      def data_error?(error) = error.is_a?(SQLite3::ConstraintException)

      # One read transaction, so every count in a report comes from one snapshot.
      def read(db)
        db.transaction(:deferred)
        yield
      ensure
        db.rollback if db.transaction_active?
      end
    end

    def self.transaction(db, before_commit: nil, after_commit: nil)
      Turnstile.pass(db.filename) do
        db.execute("BEGIN IMMEDIATE")
        begin
          result = yield
          before_commit&.call
          db.execute("COMMIT")
          after_commit&.call
          result
        ensure
          db.execute("ROLLBACK") if db.transaction_active?
        end
      end
    end

    # A queue for writers. SQLite's own lock is only polled, so a writer that
    # commits and begins again can keep every other one out until it gives up.
    # Here each writer blocks on a lock file beside the ledger and is woken when
    # the one ahead finishes. The kernel releases that lock when its holder
    # exits, however it exits.
    #
    # This only orders writers; SQLite still does the locking. A writer that
    # cannot use the queue goes straight to SQLite and waits out its busy
    # timeout as it would without one.
    module Turnstile
      SUFFIX = ".turn".freeze
      # A holder this slow is stuck or doing something long, such as a shop move.
      # A webhook waits this long plus its busy timeout before it answers 503.
      LIMIT = 1.0
      # After that, writers skip the queue for this long and then line up again.
      SKIP = 1.0

      class Expired < StandardError; end
      private_constant :Expired

      # Until when to skip the queue, for files whose holder outlasted LIMIT.
      @skip_until = {}
      @unavailable = {}

      class << self
        def pass(database)
          lock = open_lock(database) unless database.empty?
          wait(lock, database) if lock
          yield
        ensure
          lock&.close
        end

        private

        def wait(lock, database)
          return if lock.flock(File::LOCK_EX | File::LOCK_NB)
          return if now < @skip_until.fetch(database, 0)

          Timeout.timeout(LIMIT, Expired) { lock.flock(File::LOCK_EX) }
        rescue Expired
          @skip_until[database] = now + SKIP
        rescue SystemCallError => error
          unavailable(database, error) # A filesystem without locks.
        end

        def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        # Locking needs no write access, so a user who can only read the lock
        # file still takes turns with the one who created it.
        def open_lock(database)
          File.open("#{database}#{SUFFIX}", File::RDONLY)
        rescue Errno::ENOENT
          create_lock(database)
        rescue SystemCallError => error
          unavailable(database, error)
        end

        # Whoever may write the ledger must be able to read this, whatever the
        # creator's umask says.
        def create_lock(database)
          ledger = File.stat(database)
          lock = File.open("#{database}#{SUFFIX}", File::RDONLY | File::CREAT, 0o600)
          share(lock, ledger)
          lock
        rescue SystemCallError => error
          unavailable(database, error)
        end

        def share(lock, ledger)
          lock.chown(nil, ledger.gid)
        rescue Errno::EPERM
          nil
        ensure
          begin
            lock.chmod(ledger.mode & 0o666)
          rescue Errno::EPERM
            nil # Another user created it first, and has set it.
          end
        end

        # Said once, because losing the queue only shows up as 503s under load.
        def unavailable(database, error)
          return if @unavailable[database]

          @unavailable[database] = true
          Log.event("ledger_turnstile_unavailable", database: File.basename(database), error: error.class.name)
          nil
        end
      end
    end
  end
end
