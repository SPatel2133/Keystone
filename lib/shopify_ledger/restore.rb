require "fileutils"
require_relative "payments"
require_relative "storage"

module ShopifyLedger
  # Puts a backup in the ledger's place. Copying the file is not enough, because
  # a write-ahead log left beside it would be replayed over the backup. The
  # ledger being replaced is kept, never deleted, and nothing changes while any
  # process still has it open.
  class Restore
    class Refused < StandardError; end

    # SQLite replays any of these it finds beside a ledger.
    SIDECARS = %w[-wal -shm -journal].freeze

    # before_swap runs while the ledger being replaced is locked, for tests.
    def initialize(config, database: config.database, before_swap: nil)
      @config = config
      @database = database
      @before_swap = before_swap
    end

    def run(backup)
      backup = File.expand_path(backup)
      raise Refused, "backup not found" unless File.file?(backup)
      raise Refused, "that is the live ledger" if File.exist?(@database) && File.identical?(backup, @database)
      raise Refused, "the backup has a write-ahead log beside it; use a file made by bin/shopify-backup" if File.exist?("#{backup}-wal")

      incoming = "#{@database}.restoring-#{Process.pid}"
      without_reconciliation do
        copy(backup, incoming)
        report = verify(incoming)
        kept = File.exist?(@database) ? replace(incoming) : fill_gap(incoming)
        sync_directory
        report.merge(restored: @database, previous_ledger: kept,
                     next_step: "run bin/reconcile --all to repair anything since the backup").compact
      end
    ensure
      FileUtils.rm_f(["", *SIDECARS, Storage::Turnstile::SUFFIX].map { |suffix| "#{incoming}#{suffix}" }) if incoming
    end

    private

    # Reconciliation and shop moves hold this lock. A run that carried on into
    # the restored file would record a checkpoint for pages it never stored there.
    def without_reconciliation
      return yield unless @config.path

      File.open("#{@config.path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
        raise Refused, "a reconciliation or shop move is running" unless lock.flock(File::LOCK_EX | File::LOCK_NB)

        yield
      end
    end

    def copy(from, to)
      mode = File.stat(File.exist?(@database) ? @database : from).mode & 0o777
      File.open(from, "rb") do |source|
        File.open(to, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |target|
          IO.copy_stream(source, target)
          target.chmod(mode | 0o600)
          target.fsync
        end
      end
    end

    # Works on the copy, so an older backup can be upgraded without changing it.
    def verify(path)
      SQLite3::Database.new(path, readonly: true) do |db|
        integrity = db.get_first_value("PRAGMA integrity_check")
        raise Refused, "backup failed its integrity check: #{integrity}" unless integrity == "ok"
        # The first catalog is an empty file, which is no backup.
        raise Refused, "backup schema does not match this version" unless Storage.catalogs.drop(1).include?(Storage.catalog(db))
      end
      shops = @config.shops.select { |shop| @config.database_for(shop) == @database }
      Storage.new(path).connect do |db|
        { integrity: "ok", deliveries: db.get_first_value("SELECT COUNT(*) FROM inbox"),
          transactions: db.get_first_value("SELECT COUNT(*) FROM transactions"),
          totals: shops.to_h { |shop| [shop, Payments.summary(db, shop)] } }
      end
    rescue SQLite3::NotADatabaseException, SQLite3::CorruptException => error
      raise Refused, "backup cannot be read: #{error.message}"
    end

    def kept_name = "#{@database}.before-restore-#{Time.now.utc.strftime("%Y%m%dT%H%M%SZ")}"

    # The ledger itself is gone, but its log may not be.
    def fill_gap(incoming)
      left = set_sidecars_aside(kept_name)
      File.rename(incoming, @database)
      left.first
    end

    def set_sidecars_aside(kept)
      SIDECARS.select { |suffix| File.exist?("#{@database}#{suffix}") }.map do |suffix|
        "#{kept}#{suffix}".tap { |target| File.rename("#{@database}#{suffix}", target) }
      end
    end

    # Holds the old file's exclusive lock until the new one is in place, so a
    # process that starts meanwhile waits and then opens the restored ledger.
    def replace(incoming)
      kept = kept_name
      db = SQLite3::Database.new(@database, readwrite: true)
      begin
        db.busy_timeout(250)
        db.execute("PRAGMA locking_mode = EXCLUSIVE")
        # Folds the log into the old file and removes it, or fails if the file is in use.
        raise SQLite3::BusyException unless db.get_first_value("PRAGMA journal_mode = DELETE") == "delete"

        db.execute("BEGIN EXCLUSIVE")
      rescue SQLite3::BusyException, SQLite3::LockedException
        raise Refused, "the ledger is in use; stop the webhook server and workers first"
      rescue SQLite3::NotADatabaseException, SQLite3::CorruptException
        # A damaged ledger cannot be locked or folded, so its log is kept with it.
        set_sidecars_aside(kept)
      end
      @before_swap&.call
      File.link(@database, kept)
      File.rename(incoming, @database)
      kept
    ensure
      db&.close
    end

    def sync_directory
      File.open(File.dirname(@database)) { |directory| directory.fsync }
    rescue SystemCallError
      nil # Some filesystems cannot flush a directory.
    end
  end
end
