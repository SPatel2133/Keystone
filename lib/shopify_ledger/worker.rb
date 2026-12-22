require "time"
require_relative "admin"
require_relative "log"
require_relative "payments"
require_relative "storage"

module ShopifyLedger
  # Fetches each delivery's order from Shopify and records its payments.
  #
  # With worker_concurrency above 1, a drain keeps that many fetches running on
  # threads. Only the calling thread touches the database: each transaction
  # records every fetch that has finished and claims the next deliveries.
  # Shops take turns, and one shop can hold only part of the slots, so a
  # backlog or an outage at one shop does not hold up the others.
  class Worker
    Delivery = Struct.new(:id, :shop, :order_id, :attempts, :requeues, :webhook_id, :fence)
    Outcome = Struct.new(:status, :delivery, :recorded, :coalesced, :error)

    BUSY_TIMEOUT_MS = 5000
    COLUMNS = "id, shop, order_id, attempts, requeues, webhook_id".freeze
    ELIGIBLE = "processed = 0 AND parked_at IS NULL AND next_attempt_at <= ? AND (claimed_until IS NULL OR claimed_until <= ?)".freeze
    # One index seek, however many shops or deliveries are waiting.
    NEXT_SHOP = <<~SQL.freeze
      SELECT MIN(shop) FROM inbox INDEXED BY inbox_unfinished_by_shop
      WHERE processed = 0 AND parked_at IS NULL AND shop > ?
    SQL

    def initialize(config, database: config.database)
      @config = config
      @storage = Storage.new(database, busy_timeout: BUSY_TIMEOUT_MS)
      # A copy left behind by a shop move is not live; only the routed database is.
      @foreign = config.shops.reject { |shop| config.database_for(shop) == database }
      @in_flight = {}
      @last_shop = nil
      @struggling = {}
    end

    def run_once(before_commit: nil, after_commit: nil)
      step(before_commit, after_commit)
    rescue SQLite3::Exception => error
      storage_error(error)
      "retry"
    end

    # Processes eligible deliveries until none remain, `limit` outcomes are
    # recorded, or storage fails. A failed delivery is deferred by its backoff,
    # so draining always terminates.
    def drain(limit: nil, stop: nil)
      counts = { "processed" => 0, "retry" => 0, "parked" => 0 }
      @db = @storage.open
      status = @config.worker_concurrency > 1 ? drain_together(counts, limit, stop) : drain_in_turn(counts, limit, stop)
      counts.merge("status" => status)
    rescue SQLite3::Exception => error
      storage_error(error)
      counts.merge("status" => "storage_error")
    ensure
      @in_flight.clear
      @db&.close
      @db = nil
    end

    def self.delay(attempts)
      [2**([attempts, 5].min + 1), 60].min
    end

    # Upper bound on one attempt's Admin fetch: open, write and read timeouts
    # plus the capped retry delay per request, with slack. A claim lasts this long.
    def self.lease(config)
      config.api_attempts * (Admin::OPEN_TIMEOUT + Admin::WRITE_TIMEOUT + config.api_read_timeout + Admin::MAX_DELAY) + 10
    end

    private

    def storage_error(error) = Log.event("worker_storage_error", error: "#{error.class}: #{error.message}")

    # A drain keeps one connection open; a single step opens its own.
    def connect(&block) = @db ? yield(@db) : @storage.connect(&block)

    def drain_in_turn(counts, limit, stop)
      loop do
        return "stopped" if stop&.call
        return "limit" if limit && counts.values.sum >= limit

        outcome = step(nil, nil)
        return "idle" if outcome == "idle"

        counts[outcome] += 1
      end
    end

    def drain_together(counts, limit, stop)
      jobs = Queue.new
      answers = Queue.new
      threads = Array.new(@config.worker_concurrency) do
        Thread.new do
          while (delivery = jobs.pop)
            answers << [delivery, *fetch(delivery)]
          end
        end
      end
      finished = []
      stopping = false
      loop do
        stopping ||= stop ? stop.call : false
        outcomes = []
        claimed = []
        connect do |db|
          Storage.transaction(db) do
            outcomes = finished.map { |answer| settle(db, *answer) }
            running = @in_flight.except(*finished.map { |delivery, *| delivery.id }).values
            free = @config.worker_concurrency - running.size
            free = [free, limit - counts.values.sum - outcomes.compact.size - running.size].min if limit
            claimed = stopping ? [] : claim(db, free, running)
          end
        end
        finished.each { |delivery, *| @in_flight.delete(delivery.id) }
        outcomes.compact.each do |outcome|
          counts[outcome.status] += 1
          report(outcome)
        end
        claimed.each do |delivery|
          @in_flight[delivery.id] = delivery
          jobs << delivery
        end
        if @in_flight.empty?
          return "stopped" if stopping

          return limit && counts.values.sum >= limit ? "limit" : "idle"
        end

        finished = [answers.pop]
        finished << answers.pop until answers.empty?
      end
    ensure
      # Fetches only read from Shopify, so abandoning one is safe.
      threads&.each(&:kill)
    end

    def step(before_commit, after_commit)
      loop do
        delivery = connect { |db| Storage.transaction(db) { claim(db, 1, []).first } }
        return "idle" unless delivery

        result = process(delivery, before_commit, after_commit)
        return result if result
      end
    end

    # Claims up to `slots` deliveries for this process so concurrent workers do
    # not spend Admin API calls on the same delivery. A claim lapses after the
    # longest possible fetch, or at once when the claiming process has exited.
    def claim(db, slots, running)
      now = Time.now.to_i
      taken = running.dup
      claimed = []
      while claimed.size < slots && (delivery = next_delivery(db, now, taken))
        hold(db, delivery, now)
        claimed << delivery
        taken << delivery
      end
      if claimed.empty? && slots.positive? && (delivery = orphaned(db, now, running))
        hold(db, delivery, now)
        claimed << delivery
      end
      claimed
    end

    # Shops take turns in name order, starting with the shop that has the oldest
    # delivery. A shop with nothing to do right now, or no free slot, is skipped.
    def next_delivery(db, now, taken)
      row = db.get_first_row("SELECT shop FROM inbox INDEXED BY inbox_eligible WHERE #{ELIGIBLE} ORDER BY id LIMIT 1", [now, now])
      return unless row

      shop = @last_shop ? shop_after(db, @last_shop) : row.first
      first = shop
      loop do
        delivery = oldest(db, shop, now, taken) unless @foreign.include?(shop)
        if delivery
          @last_shop = shop
          return delivery
        end
        shop = shop_after(db, shop)
        return if shop == first
      end
    end

    def shop_after(db, shop) = db.get_first_value(NEXT_SHOP, [shop]) || db.get_first_value(NEXT_SHOP, [""])

    def hold(db, delivery, now)
      db.execute("UPDATE inbox SET claimed_by = ?, claimed_until = ? WHERE id = ?", [Process.pid, now + lease, delivery.id])
      # Deliveries for this order committed before the fetch starts are answered
      # by the order's state in that fetch, so they can be completed with it.
      delivery.fence = db.get_first_value("SELECT MAX(id) FROM inbox WHERE shop = ? AND order_id = ?",
                                          [delivery.shop, delivery.order_id])
    end

    # The shop's oldest eligible delivery, unless the shop has no free slot. An
    # order already being fetched waits: that fetch may complete its deliveries.
    def oldest(db, shop, now, taken)
      orders = taken.select { |delivery| delivery.shop == shop }.map(&:order_id)
      return if orders.size >= shop_slots(shop)

      others = orders.empty? ? "" : " AND order_id NOT IN (#{(['?'] * orders.size).join(', ')})"
      row = db.get_first_row(<<~SQL, [shop, now, now, *orders])
        SELECT #{COLUMNS} FROM inbox INDEXED BY inbox_unfinished_by_shop
        WHERE shop = ? AND #{ELIGIBLE}#{others}
        ORDER BY id LIMIT 1
      SQL
      Delivery.new(*row) if row
    end

    # A shop whose last fetch timed out, was throttled or got a server error
    # keeps one slot, to notice when it recovers.
    def shop_slots(shop) = @struggling[shop] ? 1 : @config.worker_shop_concurrency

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

    def lease = self.class.lease(@config)

    # Returns the order's payment entries, or nil and the error.
    def fetch(delivery)
      raise Admin::Error, "Delivery shop is no longer configured" unless @config.shop?(delivery.shop)

      [Payments.entries(Admin.new(@config, delivery.shop).order_transactions(delivery.order_id)), nil]
    rescue StandardError => error
      [nil, error]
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
        rescue Payments::Error, SQLite3::Exception => failure
          raise unless db.transaction_active?

          db.execute("ROLLBACK TO delivery")
          db.execute("RELEASE delivery")
          error = failure
        end
      end
      status = defer(db, delivery, error)
      status && Outcome.new(status, delivery, nil, nil, error)
    end

    def note_health(shop, error)
      error.is_a?(Admin::Transient) ? @struggling[shop] = true : @struggling.delete(shop)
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
    rescue Admin::Error, Payments::Error, SQLite3::Exception => error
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

    def report(outcome)
      delivery = outcome.delivery
      fields = { shop: delivery.shop, delivery: delivery.webhook_id, order: delivery.order_id, attempt: delivery.attempts + 1 }
      if outcome.status == "processed"
        Log.event("delivery_processed", **fields, recorded_transactions: outcome.recorded, coalesced_deliveries: outcome.coalesced)
      else
        Log.event("delivery_#{outcome.status}", **fields, error: "#{outcome.error.class}: #{outcome.error.message}")
      end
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
