require "json"
require "securerandom"
require "socket"
require "uri"
require_relative "admin"
require_relative "config"
require_relative "inbox"
require_relative "log"
require_relative "payments"

module ShopifyLedger
  # PostgreSQL backend for the inbox and payment ledger, for workers on several
  # machines. Claims use FOR UPDATE SKIP LOCKED plus a lease, not PIDs, because
  # a PID means nothing on another host. Payments.apply/observe/review run
  # unchanged through Database, which speaks the subset of the sqlite3 API they use.
  module Postgres
    SCHEMA = [
      <<~SQL,
        CREATE TABLE IF NOT EXISTS inbox (
          id BIGSERIAL PRIMARY KEY,
          shop TEXT NOT NULL,
          webhook_id TEXT NOT NULL,
          topic TEXT NOT NULL,
          order_id TEXT NOT NULL,
          processed INTEGER NOT NULL DEFAULT 0 CHECK (processed IN (0, 1)),
          attempts INTEGER NOT NULL DEFAULT 0,
          next_attempt_at BIGINT NOT NULL DEFAULT 0,
          last_error TEXT,
          received_at BIGINT NOT NULL,
          processed_at BIGINT,
          parked_at BIGINT,
          claimed_by TEXT,
          claimed_until BIGINT,
          UNIQUE (shop, webhook_id),
          CHECK (NOT (processed = 1 AND parked_at IS NOT NULL))
        )
      SQL
      "ALTER TABLE inbox ADD COLUMN IF NOT EXISTS last_attempt_at BIGINT",
      "ALTER TABLE inbox ADD COLUMN IF NOT EXISTS requeues INTEGER NOT NULL DEFAULT 0",
      "CREATE INDEX IF NOT EXISTS inbox_eligible ON inbox (id) WHERE processed = 0 AND parked_at IS NULL",
      "CREATE INDEX IF NOT EXISTS inbox_by_shop_order ON inbox (shop, order_id)",
      <<~SQL,
        CREATE TABLE IF NOT EXISTS transactions (
          shop TEXT NOT NULL,
          transaction_id TEXT NOT NULL,
          order_id TEXT NOT NULL,
          currency TEXT NOT NULL,
          kind TEXT NOT NULL CHECK (kind IN ('SALE', 'CAPTURE', 'REFUND')),
          amount TEXT NOT NULL,
          recorded_at BIGINT,
          source TEXT,
          presentment_currency TEXT,
          presentment_amount TEXT,
          parent_transaction_id TEXT,
          PRIMARY KEY (shop, transaction_id)
        )
      SQL
      <<~SQL,
        CREATE TABLE IF NOT EXISTS payment_events (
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
          first_seen_at BIGINT NOT NULL,
          updated_at BIGINT NOT NULL,
          PRIMARY KEY (shop, transaction_id)
        )
      SQL
      "CREATE INDEX IF NOT EXISTS payment_events_by_shop_order ON payment_events (shop, order_id)",
      "CREATE TABLE IF NOT EXISTS checkpoints (shop TEXT PRIMARY KEY, synced_through TEXT NOT NULL)",
      "CREATE TABLE IF NOT EXISTS reconciliation_starts (shop TEXT PRIMARY KEY, window_start TEXT NOT NULL)",
      <<~SQL,
        CREATE TABLE IF NOT EXISTS reconciliation_runs (
          id BIGSERIAL PRIMARY KEY,
          shop TEXT NOT NULL,
          window_start TEXT NOT NULL,
          window_end TEXT NOT NULL,
          status TEXT NOT NULL CHECK (status IN ('running', 'failed', 'completed')),
          started_at BIGINT NOT NULL,
          updated_at BIGINT NOT NULL,
          finished_at BIGINT,
          attempts INTEGER NOT NULL DEFAULT 1 CHECK (attempts >= 1),
          pages INTEGER NOT NULL DEFAULT 0 CHECK (pages >= 0),
          orders INTEGER NOT NULL DEFAULT 0 CHECK (orders >= 0),
          cursor TEXT,
          last_error TEXT
        )
      SQL
      "CREATE UNIQUE INDEX IF NOT EXISTS one_open_run_per_shop ON reconciliation_runs (shop) WHERE status <> 'completed'"
    ].freeze
    # Each step upgrades what the one before left. The first also adopts tables
    # made before versions were recorded, so it only adds what is missing. Its
    # column additions come before its indexes: taking the strongest lock first
    # means the upgrade cannot deadlock by asking for more later.
    MIGRATIONS = [
      SCHEMA,
      # Each shop's oldest unfinished delivery, for shops taking turns.
      ["CREATE INDEX IF NOT EXISTS inbox_unfinished_by_shop ON inbox (shop, id) WHERE processed = 0 AND parked_at IS NULL"],
      # One order's payments, for audits and payment review.
      ["CREATE INDEX IF NOT EXISTS transactions_by_shop_order ON transactions (shop, order_id)"]
    ].freeze
    # How long an upgrade waits for a busy table before giving up, so it does
    # not leave webhooks and workers queued behind it.
    MIGRATION_LOCK_TIMEOUT_MS = 2000
    # SQLSTATE classes that mean the data was refused: bad data, broken
    # constraints, size limits and errors raised by triggers. Anything else is
    # the database's own trouble.
    DATA_ERRORS = %w[22 23 44 54 P0].freeze
    TABLES = %w[inbox transactions payment_events checkpoints reconciliation_starts reconciliation_runs
                schema_migrations].freeze

    # Whether this failure is the fault of the data being stored.
    def self.data_error?(error)
      # The driver refuses a NUL byte before PostgreSQL sees it.
      return error.message.include?("null byte") if error.is_a?(ArgumentError)

      state = error.respond_to?(:result) && error.result&.error_field(PG::Result::PG_DIAG_SQLSTATE)
      state ? DATA_ERRORS.include?(state[0, 2]) : false
    end

    def self.scratch_schema_name
      "shopify_ledger_scratch_#{Process.pid}_#{SecureRandom.hex(4)}"
    end

    def self.scratch_url(url, schema)
      raise ArgumentError, "invalid PostgreSQL schema" unless schema.match?(/\A[a-z_][a-z0-9_]*\z/i)

      return "#{url} options='-csearch_path=#{schema}'" unless url.start_with?("postgres://", "postgresql://")

      separator = URI.parse(url).query.to_s.empty? ? "?" : "&"
      "#{url}#{separator}options=-csearch_path%3D#{schema}"
    end

    def self.load_driver
      require "pg"
    rescue LoadError
      raise LoadError, "the pg gem is not installed; run: bundle config set --local with postgres && bundle install"
    end

    class Database
      # Without these, a server that stops answering is waited on for good.
      NETWORK = { connect_timeout: 5, keepalives: 1, keepalives_idle: 30, keepalives_interval: 10,
                  keepalives_count: 3, tcp_user_timeout: 60_000 }.freeze

      # The timeouts, in milliseconds, bound waiting for a lock and running one
      # statement. Workers and tools can wait; webhooks pass much shorter ones.
      def initialize(url, lock_timeout: 5000, statement_timeout: 60_000)
        Postgres.load_driver
        @url = url
        @timeouts = { lock_timeout: lock_timeout, statement_timeout: statement_timeout }
        # A value named in the URL wins over ours.
        named = PG::Connection.conninfo_parse(url).filter_map { |option| option[:keyword].to_sym if option[:val] }
        @network = NETWORK.except(*named)
        connect
      end

      # Lost, closed, or connected without the settings below taking effect.
      def broken? = @connection.finished? || @connection.status != PG::CONNECTION_OK || !@configured

      # Makes a new connection. The driver's own reset closes the old one for good
      # when it fails, as it does while the server restarts, and every later try
      # fails with it.
      def reset
        close
        connect
      end

      def execute(statement, parameters = [], &block)
        index = 0
        rows = @connection.exec_params(statement.gsub("?") { "$#{index += 1}" }, parameters).values
        block ? rows.each(&block) : rows
      end

      def get_first_row(statement, parameters = []) = execute(statement, parameters).first
      def get_first_value(statement, parameters = []) = get_first_row(statement, parameters)&.first
      def transaction(&block) = @connection.transaction { block.call(self) }

      def close
        @connection.close unless @connection.finished?
      end

      # Every command calls this, so a current schema is only read: DDL locks
      # tables even when there is nothing left to create.
      def migrate
        return self if schema_version == MIGRATIONS.size

        @connection.transaction do
          # Another process may be upgrading; wait for it rather than give up.
          @connection.exec("SET LOCAL statement_timeout = 0")
          @connection.exec("SET LOCAL lock_timeout = 0")
          @connection.exec("SELECT pg_advisory_xact_lock(7243105118)")
          @connection.exec("SET LOCAL lock_timeout = #{MIGRATION_LOCK_TIMEOUT_MS}")
          upgrade
        end
        self
      end

      private

      def schema_version
        return 0 unless get_first_value("SELECT to_regclass('schema_migrations') IS NOT NULL")

        get_first_value("SELECT COALESCE(MAX(version), 0) FROM schema_migrations")
      end

      def upgrade
        # Creating the table first also refreshes what this session knows about
        # it: asking by name can answer from before the wait for the lock.
        @connection.exec("CREATE TABLE IF NOT EXISTS schema_migrations (version INTEGER PRIMARY KEY, applied_at BIGINT NOT NULL)")
        version = get_first_value("SELECT COALESCE(MAX(version), 0) FROM schema_migrations")
        raise ArgumentError, "incompatible PostgreSQL ledger schema (version #{version})" if version > MIGRATIONS.size

        MIGRATIONS.drop(version).each.with_index(version + 1) do |statements, step|
          statements.each { |statement| @connection.exec(statement) }
          execute("INSERT INTO schema_migrations (version, applied_at) VALUES (?, ?)", [step, Time.now.to_i])
        end
      end

      def connect
        @configured = false
        @connection = PG.connect(@url, **@network)
        @connection.type_map_for_results = PG::BasicTypeMapForResults.new(@connection)
        configure
      end

      def configure
        @connection.exec("SET client_min_messages TO warning")
        @timeouts.each { |name, milliseconds| @connection.exec("SET #{name} = #{Integer(milliseconds)}") }
        # A webhook is acknowledged once committed, so a commit must reach the
        # server's disk whatever its default says. remote_apply asks for more.
        unless @connection.exec("SHOW synchronous_commit").getvalue(0, 0) == "remote_apply"
          @connection.exec("SET synchronous_commit = on")
        end
        @configured = true
      end
    end

    # Returns true for a new delivery. A redelivery must name the same topic
    # and order, as with SQLite.
    # Lets Reconciliation run unchanged against PostgreSQL.
    class Store
      def initialize(db)
        @db = db
      end

      def connect
        @db.reset if @db.broken?
        yield(@db)
      end

      def transaction(db) = db.transaction { yield }
      # Reconciliation parks an order whose data is refused and goes on with the rest.
      def data_error?(error) = Postgres.data_error?(error)

      # An operator's retry frees a claim whose worker may have died, so the
      # delivery need not wait for the lease to end.
      def release(db, shop, webhook_id)
        db.execute("UPDATE inbox SET claimed_by = NULL, claimed_until = NULL WHERE shop = ? AND webhook_id = ? AND processed = 0",
                   [shop, webhook_id])
      end

      def read(db)
        db.execute("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
        yield
      ensure
        db.execute("ROLLBACK")
      end
    end

    def self.receive(db, shop:, webhook_id:, topic:, order_id:)
      inserted = db.execute(<<~SQL, [shop, webhook_id, topic, order_id, Time.now.to_i]).any?
        INSERT INTO inbox (shop, webhook_id, topic, order_id, received_at) VALUES (?, ?, ?, ?, ?)
        ON CONFLICT (shop, webhook_id) DO NOTHING RETURNING id
      SQL
      return true if inserted

      original = db.get_first_row("SELECT topic, order_id FROM inbox WHERE shop = ? AND webhook_id = ?", [shop, webhook_id])
      raise ShopifyLedger::Inbox::IdentityConflict unless original == [topic, order_id]

      false
    end

    # Stores the rows that are new, in one statement and so one commit, and
    # returns their [shop, webhook_id]. Sorting means two servers given the same
    # deliveries lock them in the same order, so they cannot deadlock. Of two
    # rows with one key, the earlier stays first.
    def self.receive_group(db, rows)
      now = Time.now.to_i
      sorted = rows.sort_by.with_index { |row, index| [row[0], row[1], index] }
      values = (["(?, ?, ?, ?, ?)"] * rows.size).join(", ")
      db.execute(<<~SQL, sorted.flat_map { |row| [*row, now] })
        INSERT INTO inbox (shop, webhook_id, topic, order_id, received_at) VALUES #{values}
        ON CONFLICT (shop, webhook_id) DO NOTHING RETURNING shop, webhook_id
      SQL
    end

    # Webhook ingest into PostgreSQL, with Inbox's group commit: requests that
    # arrive during a commit are stored by the next one. Only the committing
    # request uses the connection, because a PG connection is not thread-safe.
    class Inbox < ShopifyLedger::Inbox
      # Shopify gives up after 5 s. A locked or stalled database answers 503
      # well before that, and the delivery is sent again.
      LOCK_TIMEOUT_MS = 1000
      STATEMENT_TIMEOUT_MS = 2000

      def initialize(url, on_group: nil)
        super(nil, on_group: on_group)
        Database.new(url).tap(&:migrate).close
        @db = Database.new(url, lock_timeout: LOCK_TIMEOUT_MS, statement_timeout: STATEMENT_TIMEOUT_MS)
      end

      def close = @db.close

      private

      # The pg gem lets other threads run while it waits for the server, so a
      # group forms during each commit without pausing to collect one.
      def gather = nil

      def write(batch)
        @db.reset if @db.broken?
        begin
          store(batch)
        rescue PG::Error
          raise unless @db.broken?

          # A connection that died since the last webhook, as when the server was
          # replaced, only shows it when it is used. Storing again is harmless.
          @db.reset
          store(batch)
        end
      rescue PG::DataException, PG::IntegrityConstraintViolation, ArgumentError
        # One row PostgreSQL cannot store rejects the statement for all of them.
        batch.each { |entry| write_alone(entry) }
      end

      def store(batch)
        inserted = Postgres.receive_group(@db, batch.map(&:row))
        batch.each do |entry|
          entry.inserted = !inserted.delete(entry.row.first(2)).nil?
          compare(entry) unless entry.inserted
        end
      end

      def compare(entry)
        original = @db.get_first_row("SELECT topic, order_id FROM inbox WHERE shop = ? AND webhook_id = ?",
                                     entry.row.first(2))
        entry.error = IdentityConflict.new unless original == entry.row.last(2)
      end

      def write_alone(entry)
        shop, webhook_id, topic, order_id = entry.row
        entry.inserted = Postgres.receive(@db, shop: shop, webhook_id: webhook_id, topic: topic, order_id: order_id)
      rescue PG::DataException, PG::IntegrityConstraintViolation, ArgumentError, IdentityConflict => error
        entry.error = error
      end
    end
  end
end

require_relative "postgres/worker"
require_relative "postgres/cli"
