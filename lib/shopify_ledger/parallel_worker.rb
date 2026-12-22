require "time"
require_relative "admin"
require_relative "log"
require_relative "payments"

module ShopifyLedger
  # Fetches each delivery's order from Shopify and has a database record its
  # payments. This is the part both databases share: which delivery comes next,
  # and how many fetches run at once.
  #
  # With worker_concurrency above 1, a drain keeps that many fetches running on
  # threads. Only the calling thread touches the database, between fetches.
  # Shops take turns, and one shop can hold only part of the slots, so a
  # backlog or an outage at one shop does not hold up the others.
  #
  # A subclass supplies the database:
  #   storage_errors                        what its driver raises
  #   transaction { |db| }                  runs a claim
  #   exchange(finished) { |db, recorded| } records fetches, then claims more
  #   process(delivery, before, after)      records one fetch; nil if it was stale
  #   oldest_shop, shop_after, take, mark   the queries behind a claim
  class ParallelWorker
    Delivery = Struct.new(:id, :shop, :order_id, :attempts, :requeues, :webhook_id, :fence)
    Outcome = Struct.new(:status, :delivery, :recorded, :coalesced, :error)

    COLUMNS = "id, shop, order_id, attempts, requeues, webhook_id".freeze
    # How often a drain with a free slot looks for new deliveries, in seconds.
    POLL = 1

    def self.delay(attempts)
      [2**([attempts, 5].min + 1), 60].min
    end

    # Upper bound on one attempt's Admin fetch: open, write and read timeouts
    # plus the capped retry delay per request, with slack. A claim lasts this long.
    def self.lease(config)
      config.api_attempts * (Admin::OPEN_TIMEOUT + Admin::WRITE_TIMEOUT + config.api_read_timeout + Admin::MAX_DELAY) + 10
    end

    def initialize(config)
      @config = config
      @in_flight = {}
      @last_shop = nil
      @struggling = {}
    end

    def run_once(before_commit: nil, after_commit: nil)
      open_step
      step(before_commit, after_commit)
    rescue *storage_errors => error
      storage_error(error)
      "retry"
    ensure
      close_step
      @in_flight.clear
    end

    # Processes eligible deliveries until none remain, `limit` outcomes are
    # recorded, or storage fails. A failed delivery is deferred by its backoff,
    # so draining always terminates.
    def drain(limit: nil, stop: nil)
      counts = { "processed" => 0, "retry" => 0, "parked" => 0 }
      open_session
      status = @config.worker_concurrency > 1 ? drain_together(counts, limit, stop) : drain_in_turn(counts, limit, stop)
      counts.merge("status" => status)
    rescue *storage_errors => error
      storage_error(error)
      counts.merge("status" => "storage_error")
    ensure
      close_session
      @in_flight.clear
    end

    private

    def storage_error(error) = Log.event("worker_storage_error", error: "#{error.class}: #{error.message}")

    def open_step = nil
    def close_step = nil
    def open_session = nil
    def close_session = nil
    # True once storage has failed too often for a drain to carry on.
    def halted? = false
    # Shops another database answers for.
    def skip?(_shop) = false
    # A delivery whose claim can be taken over before its lease ends.
    def orphaned(_db, _now, _running) = nil

    def drain_in_turn(counts, limit, stop)
      loop do
        return "stopped" if stop&.call
        return "storage_error" if halted?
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
        outcomes, claimed = exchange(finished) do |db, recorded|
          running = @in_flight.except(*finished.map { |delivery, *| delivery.id }).values
          free = @config.worker_concurrency - running.size
          free = [free, limit - counts.values.sum - recorded - running.size].min if limit
          stopping || halted? ? [] : claim(db, free, running)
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
          return "storage_error" if halted?

          return limit && counts.values.sum >= limit ? "limit" : "idle"
        end

        finished = [wait_for(answers, looking: !stopping && @in_flight.size < @config.worker_concurrency)].compact
        finished << answers.pop until answers.empty?
      end
    ensure
      # Fetches only read from Shopify, so abandoning one is safe.
      threads&.each(&:kill)
    end

    # With a slot free, a delivery that arrives now is picked up soon, not when
    # the slowest fetch returns.
    def wait_for(answers, looking:) = looking ? answers.pop(timeout: POLL) : answers.pop

    def step(before_commit, after_commit)
      loop do
        delivery = transaction { |db| claim(db, 1, []).first }
        return "idle" unless delivery

        @in_flight[delivery.id] = delivery
        result = process(delivery, before_commit, after_commit)
        @in_flight.delete(delivery.id)
        return result if result
      end
    end

    # Claims up to `slots` deliveries for this process so concurrent workers do
    # not spend Admin API calls on the same delivery.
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
      first = oldest_shop(db, now)
      return unless first

      shop = @last_shop ? shop_after(db, @last_shop) : first
      # Other workers can finish a shop's deliveries while this looks, so the
      # round ends at any shop already seen, not only at the one it started on.
      seen = {}
      while shop && !seen[shop]
        seen[shop] = true
        delivery = oldest(db, shop, now, taken) unless skip?(shop)
        if delivery
          @last_shop = shop
          return delivery
        end
        shop = shop_after(db, shop)
      end
    end

    def hold(db, delivery, now)
      mark(db, delivery, now)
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
      row = take(db, shop, now, others, orders)
      Delivery.new(*row) if row
    end

    # A shop whose last fetch timed out, was throttled or got a server error
    # keeps one slot, to notice when it recovers.
    def shop_slots(shop) = @struggling[shop] ? 1 : @config.worker_shop_concurrency

    def note_health(shop, error)
      error.is_a?(Admin::Transient) ? @struggling[shop] = true : @struggling.delete(shop)
    end

    # Returns the order's payment entries, or nil and the error.
    def fetch(delivery)
      raise Admin::Error, "Delivery shop is no longer configured" unless @config.shop?(delivery.shop)

      [Payments.entries(Admin.new(@config, delivery.shop).order_transactions(delivery.order_id)), nil]
    rescue StandardError => error
      [nil, error]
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
  end
end
