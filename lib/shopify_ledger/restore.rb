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

    def initialize(config, database: config.database)
      @config = config
      @database = database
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
        kept = File.exist?(@database) ? replace(incoming) : File.rename(incoming, @database) && nil
        sync_directory
        report.merge(restored: @database, previous_ledger: kept,
                     next_step: "run bin/reconcile --all to repair anything since the backup").compact
      end
    ensure
      FileUtils.rm_f(incoming) if incoming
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

    def verify(path)
      db = SQLite3::Database.new(path, readonly: true)
      integrity = db.get_first_value("PRAGMA integrity_check")
      raise Refused, "backup failed its integrity check: #{integrity}" unless integrity == "ok"
      raise Refused, "backup schema does not match this version" unless Storage.catalog(db) == Storage.catalogs.last

      shops = @config.shops.select { |shop| @config.database_for(shop) == @database }
      { integrity: integrity, deliveries: db.get_first_value("SELECT COUNT(*) FROM inbox"),
        transactions: db.get_first_value("SELECT COUNT(*) FROM transactions"),
        totals: shops.to_h { |shop| [shop, Payments.summary(db, shop)] } }
    rescue SQLite3::NotADatabaseException, SQLite3::CorruptException => error
      raise Refused, "backup cannot be read: #{error.message}"
    ensure
      db&.close
    end

    # Holds the old file's exclusive lock until the new one is in place, so a
    # process that starts meanwhile waits and then opens the restored ledger.
    def replace(incoming)
      kept = "#{@database}.before-restore-#{Time.now.utc.strftime("%Y%m%dT%H%M%SZ")}"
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
        %w[-wal -shm].each { |suffix| File.rename("#{@database}#{suffix}", "#{kept}#{suffix}") if File.exist?("#{@database}#{suffix}") }
      end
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
