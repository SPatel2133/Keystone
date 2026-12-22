require_relative "parallel_worker"
require_relative "storage"

module ShopifyLedger
  # The SQLite side of ParallelWorker. Each transaction records every fetch that
  # has finished and claims the next deliveries, so one commit covers both.
  class Worker < ParallelWorker
    BUSY_TIMEOUT_MS = 5000
    ELIGIBLE = "processed = 0 AND parked_at IS NULL AND next_attempt_at <= ? AND (claimed_until IS NULL OR claimed_until <= ?)".freeze
    # One index seek, however many shops or deliveries are waiting.
    NEXT_SHOP = <<~SQL.freeze
      SELECT MIN(shop) FROM inbox INDEXED BY inbox_unfinished_by_shop
      WHERE processed = 0 AND parked_at IS NULL AND shop > ?
    SQL

    def initialize(config, database: config.database)
      super(config)
      @storage = Storage.new(database, busy_timeout: BUSY_TIMEOUT_MS)
      # A copy left behind by a shop move is not live; only the routed database is.
      @foreign = config.shops.reject { |shop| config.database_for(shop) == database }
    end

    private

    def storage_errors = [SQLite3::Exception]

    def connect = yield(@db)

    # Open from claim to result, so bin/shopify-restore sees the ledger is in use
    # and cannot put another file in its place during a fetch.
    def open_session
      @db = @storage.open
    end

    def close_session
      @db&.close
      @db = nil
    end

    alias open_step open_session
    alias close_step close_session

    def transaction
      connect { |db| Storage.transaction(db) { yield db } }
    end

    def exchange(finished)
      outcomes = []
      claimed = transaction do |db|
        outcomes = finished.map { |answer| settle(db, *answer) }
        yield db, outcomes.compact.size
      end
      [outcomes, claimed]
    end

    def skip?(shop) = @foreign.include?(shop)

    def oldest_shop(db, now)
      db.get_first_value("SELECT shop FROM inbox INDEXED BY inbox_eligible WHERE #{ELIGIBLE} ORDER BY id LIMIT 1", [now, now])
    end

    def shop_after(db, shop) = db.get_first_value(NEXT_SHOP, [shop]) || db.get_first_value(NEXT_SHOP, [""])

    def take(db, shop, now, others, orders)
      db.get_first_row(<<~SQL, [shop, now, now, *orders])
        SELECT #{COLUMNS} FROM inbox INDEXED BY inbox_unfinished_by_shop
        WHERE shop = ? AND #{ELIGIBLE}#{others}
        ORDER BY id LIMIT 1
      SQL
    end

    # A claim lapses after the longest possible fetch, or at once when the
    # claiming process has exited.
    def mark(db, delivery, now)
      db.execute("UPDATE inbox SET claimed_by = ?, claimed_until = ? WHERE id = ?",
                 [Process.pid, now + self.class.lease(@config), delivery.id])
    end

    # A delivery whose claim belongs to a process that has exited.
    def orphaned(db, now, running)
      rows = db.execute(<<~SQL, [now])
        SELECT #{COLUMNS}, claimed_by FROM inbox INDEXED BY inbox_claimed
        WHERE claimed_by IS NOT NULL AND processed = 0 AND parked_at IS NULL AND next_attempt_at <= ?
        ORDER BY id
      SQL
      held = running.map(&:id)
      row = rows.find do |id, shop, *_, claimed_by|
        !held.include?(id) && !@foreign.include?(shop) && !alive?(claimed_by)
      end
      Delivery.new(*row.first(6)) if row
    end

    # SQLite is a local file, so every worker shares this host's process table.
    def alive?(pid)
      return false if pid == Process.pid

      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end

    # Records one finished fetch inside the shared transaction. A delivery that
    # cannot be recorded rolls back only its own changes.
    def settle(db, delivery, entries, error)
      raise error unless error.nil? || error.is_a?(Admin::Error) || error.is_a?(Payments::Error)

      note_health(delivery.shop, error)
      unless error
        begin
          db.execute("SAVEPOINT delivery")
          applied = apply(db, delivery, entries)
          db.execute("RELEASE delivery")
          return applied && Outcome.new("processed", delivery, *applied)
        rescue Payments::Error, SQLite3::ConstraintException => failure
          db.execute("ROLLBACK TO delivery")
          db.execute("RELEASE delivery")
          error = failure
        end
      end
      status = defer(db, delivery, error)
      status && Outcome.new(status, delivery, nil, nil, error)
    end

    def process(delivery, before_commit, after_commit)
      entries, error = fetch(delivery)
      note_health(delivery.shop, error)
      raise error if error

      applied = nil
      connect do |db|
        # Another worker may have finished while this one was fetching.
        Storage.transaction(
          db,
          before_commit: -> { before_commit&.call if applied },
          after_commit: -> { after_commit&.call if applied }
        ) { applied = apply(db, delivery, entries) }
      end
      return unless applied

      report(Outcome.new("processed", delivery, *applied))
      "processed"
    rescue SQLite3::BusyException => error
      deferred(delivery, error) { |db| defer_busy(db, delivery, error) }
    rescue Admin::Error, Payments::Error, SQLite3::ConstraintException => error
      # Any other storage error, such as a full disk, is not the delivery's fault.
      deferred(delivery, error) { |db| defer(db, delivery, error) }
    end

    # Records the order's payments and completes its deliveries. Returns the
    # numbers of new payments and of other deliveries completed, or nil when
    # another worker already finished this delivery or an operator parked it.
    def apply(db, delivery, entries)
      id, shop, order_id = delivery.to_a
      return unless db.get_first_value(<<~SQL, [id, shop, delivery.webhook_id])
        SELECT 1 FROM inbox WHERE id = ? AND shop = ? AND webhook_id = ? AND processed = 0 AND parked_at IS NULL
      SQL

      recorded = Payments.apply(db, shop, order_id, entries, source: "delivery:#{delivery.webhook_id}")
      now = Time.now.to_i
      db.execute(<<~SQL, [now, now, id])
        UPDATE inbox SET processed = 1, next_attempt_at = 0, last_error = NULL,
                         last_attempt_at = ?, processed_at = ?, claimed_by = NULL, claimed_until = NULL
        WHERE id = ?
      SQL
      db.execute(<<~SQL, [now, now, shop, order_id, id, delivery.fence])
        UPDATE inbox SET processed = 1, next_attempt_at = 0, last_error = NULL,
                         last_attempt_at = ?, processed_at = ?, claimed_by = NULL, claimed_until = NULL
        WHERE shop = ? AND order_id = ? AND processed = 0 AND parked_at IS NULL AND id <> ? AND id <= ?
      SQL
      [recorded, db.changes]
    end

    def deferred(delivery, error, &block)
      status = connect { |db| Storage.transaction(db) { block.call(db) } }
      return unless status

      report(Outcome.new(status, delivery, nil, nil, error))
      status
    rescue SQLite3::Exception => storage_error
      Log.event("delivery_retry_unrecorded", error: "#{storage_error.class}: #{storage_error.message}")
      "retry"
    end

    # A locked database is not the delivery's fault, so no attempt is used up.
    def defer_busy(db, delivery, error)
      now = Time.now.to_i
      db.execute(<<~SQL, [now + self.class.delay(delivery.attempts), error.message, now, delivery.id, delivery.requeues])
        UPDATE inbox SET next_attempt_at = ?, last_error = ?, last_attempt_at = ?,
                         claimed_by = NULL, claimed_until = NULL
        WHERE id = ? AND processed = 0 AND parked_at IS NULL AND requeues = ?
      SQL
      db.changes == 1 ? "retry" : release(db, delivery)
    end

    # Someone else changed the delivery during the fetch, such as an operator's
    # retry. It must not stay claimed until the lease ends.
    def release(db, delivery)
      db.execute("UPDATE inbox SET claimed_by = NULL, claimed_until = NULL WHERE id = ? AND claimed_by = ? AND processed = 0",
                 [delivery.id, Process.pid])
      nil
    end

    # Returns "retry" or "parked", or nil when another worker changed the row first.
    def defer(db, delivery, error)
      now = Time.now.to_i
      attempts = delivery.attempts
      parked = attempts + 1 >= @config.max_attempts
      values = [now + self.class.delay(attempts), error.message, now, parked ? now : nil]
      db.execute(<<~SQL, [*values, delivery.id, attempts, delivery.requeues])
        UPDATE inbox SET attempts = attempts + 1, next_attempt_at = ?, last_error = ?,
                         last_attempt_at = ?, parked_at = ?, claimed_by = NULL, claimed_until = NULL
        WHERE id = ? AND processed = 0 AND parked_at IS NULL AND attempts = ? AND requeues = ?
      SQL
      return release(db, delivery) unless db.changes == 1

      parked ? "parked" : "retry"
    end
  end
end
