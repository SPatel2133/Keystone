require_relative "deadlines"
require_relative "storage"

module ShopifyLedger
  # Whether the ledger can take a delivery, without writing to it.
  class Health
    # A failed write marks the ledger unusable for this long. It then recovers
    # by itself, so a server taken out of rotation is tried again.
    FAILURE_MEMORY = 60

    def initialize(config, postgres_url: nil)
      @config = config
      @postgres_url = postgres_url
      @lock = Mutex.new
      @failures = Mutex.new
      @failed_at = {}
    end

    # Kept per database: one shop's success says nothing about another's file.
    def failed!(database) = @failures.synchronize { @failed_at[database] = Deadlines.now }
    def recovered!(database) = @failures.synchronize { @failed_at.delete(database) }

    def usable?
      recent = @failures.synchronize { @failed_at.values.any? { |at| Deadlines.now - at < FAILURE_MEMORY } }
      return false if recent
      return postgres_usable? if @postgres_url

      @config.all_databases.all? { |path| sqlite_usable?(path) }
    end

    private

    # Opened read-only: an ordinary connection could replay an old write-ahead
    # log over a ledger that was swapped in while the server was running.
    def sqlite_usable?(path)
      directory = File.dirname(path)
      return File.writable?(directory) unless File.exist?(path)
      return false unless File.writable?(path) && File.writable?(directory)

      db = SQLite3::Database.new(path, readonly: true)
      db.busy_handler_timeout = 250
      Storage.catalogs.include?(Storage.catalog(db))
    rescue SQLite3::Exception, SystemCallError
      false
    ensure
      db&.close
    end

    def postgres_usable?
      @lock.synchronize do
        @probe ||= Postgres::Database.new(@postgres_url)
        @probe.execute("SELECT 1 FROM inbox LIMIT 1")
        true
      rescue PG::Error
        begin
          @probe&.close
        rescue PG::Error
          nil
        end
        @probe = nil
        false
      end
    end
  end
end
