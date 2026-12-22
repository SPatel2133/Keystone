require "securerandom"
require_relative "../worker"

module ShopifyLedger
  module Postgres
    class Worker
      # Leases and backoffs are compared between machines, so both come from the
      # one clock they share.
      CLOCK = "floor(extract(epoch from clock_timestamp()))::bigint".freeze
      # SQLSTATE classes that mean the delivery's data was refused: bad data,
      # broken constraints, size limits and errors raised by triggers. Anything
      # else is the database's own trouble and uses up no attempt.
      DATA_ERRORS = %w[22 23 44 54 P0].freeze
      TRIES = 3
      # A drain stops after this many deliveries in a row hit a database
      # failure, rather than spending an Admin call on every one that waits.
      FAILURE_LIMIT = 5

      # The suffix tells this process from an earlier one, or a second one,
      # given the same name.
      def initialize(config, db, owner: "#{Socket.gethostname}:#{Process.pid}")
        @config = config
        @db = db
        @owner = "#{owner}:#{SecureRandom.hex(4)}"
      end

      def drain
        counts = { "processed" => 0, "retry" => 0, "parked" => 0 }
        @failures = 0
        while @failures < FAILURE_LIMIT
          outcome = step(nil, nil)
          return counts.merge("status" => "idle") if outcome == "idle"

          counts[outcome] += 1
        end
        counts.merge("status" => "storage_error")
      rescue PG::Error => error
        storage_error(error)
        counts.merge("status" => "storage_error")
      end

      def run_once(before_commit: nil, after_commit: nil)
        @failures = 0
        step(before_commit, after_commit)
      rescue PG::Error => error
        storage_error(error)
        "retry"
      end

      private

      def storage_error(error) = Log.event("worker_storage_error", error: describe(error))
      def describe(error) = "#{error.class}: #{error.message}".scrub.delete("\u0000")

      def step(before_commit, after_commit)
        loop do
          claim = with_retries { claim_next } or return "idle"
          outcome = process(claim, before_commit, after_commit)
          # Nothing to record: another worker or an operator got there first.
          return outcome if outcome
        end
      end

      def process(claim, before_commit, after_commit)
        id, shop, order_id, attempts, requeues, webhook_id = claim
        fence = with_retries do
          @db.get_first_value("SELECT MAX(id) FROM inbox WHERE shop = ? AND order_id = ?", [shop, order_id])
        end
        raise Admin::Error, "Delivery shop is no longer configured" unless @config.shop?(shop)

        entries = Payments.entries(Admin.new(@config, shop).order_transactions(order_id))
        applied = with_retries { complete(id, shop, order_id, webhook_id, fence, entries, before_commit) }
        return unless applied

        @failures = 0
        after_commit&.call
        "processed"
      rescue Admin::Error, Payments::Error => error
        failed(id, attempts, requeues, error)
      rescue PG::Error => error
        data_error?(error) ? failed(id, attempts, requeues, error) : postpone(id, attempts, requeues, error)
      rescue ArgumentError => error
        # The driver refuses a NUL byte before PostgreSQL sees it.
        raise unless error.message.include?("null byte")

        failed(id, attempts, requeues, error)
      end

      # Records the order's payments and completes its deliveries. Returns false
      # when another worker already finished this one or an operator parked it.
      def complete(id, shop, order_id, webhook_id, fence, entries, before_commit)
        @db.transaction do |db|
          # Lock every same-order row this completion may touch, in id order, so
          # concurrent completions of one order queue instead of deadlocking.
          db.execute("SELECT id FROM inbox WHERE shop = ? AND order_id = ? AND id <= ? ORDER BY id FOR UPDATE",
                     [shop, order_id, fence])
          next false unless db.get_first_value(<<~SQL, [id, shop, webhook_id])
            SELECT 1 FROM inbox WHERE id = ? AND shop = ? AND webhook_id = ? AND processed = 0 AND parked_at IS NULL
          SQL

          Payments.apply(db, shop, order_id, entries, source: "delivery:#{webhook_id}")
          now = Time.now.to_i
          db.execute(<<~SQL, [now, now, shop, order_id, fence])
            UPDATE inbox SET processed = 1, next_attempt_at = 0, processed_at = ?, last_attempt_at = ?,
                             last_error = NULL, claimed_by = NULL, claimed_until = NULL
            WHERE shop = ? AND order_id = ? AND processed = 0 AND parked_at IS NULL AND id <= ?
          SQL
          before_commit&.call
          true
        end
      end

      # A deadlock or a lost connection says nothing about the work, which is
      # safe to repeat: every statement re-checks what is still unfinished.
      def with_retries
        tries = 0
        begin
          tries += 1
          @db.reset if @db.broken?
          yield
        rescue PG::Error => error
          retry if tries < TRIES && (@db.broken? || error.is_a?(PG::TransactionRollback))

          raise
        end
      end

      def data_error?(error)
        state = error.respond_to?(:result) && error.result&.error_field(PG::Result::PG_DIAG_SQLSTATE)
        state ? DATA_ERRORS.include?(state[0, 2]) : false
      end

      def failed(id, attempts, requeues, error)
        @failures = 0
        with_retries { defer(id, attempts, requeues, error) }
      rescue PG::Error => unrecorded
        unrecorded_failure(unrecorded)
      end

      # Backs the delivery off without using up an attempt.
      def postpone(id, attempts, requeues, error)
        @failures += 1
        values = [describe(error), ShopifyLedger::Worker.delay(attempts), Time.now.to_i, id, requeues, @owner]
        updated = with_retries do
          @db.execute(<<~SQL, values)
            UPDATE inbox SET last_error = ?, next_attempt_at = #{CLOCK} + ?, last_attempt_at = ?,
                             claimed_by = NULL, claimed_until = NULL
            WHERE id = ? AND processed = 0 AND parked_at IS NULL AND requeues = ? AND claimed_by = ?
            RETURNING id
          SQL
        end
        return release(id) if updated.empty?

        Log.event("delivery_retry", delivery: id, error: describe(error))
        "retry"
      rescue PG::Error => unrecorded
        unrecorded_failure(unrecorded)
      end

      # The claim lapses by itself, and the delivery is fetched again.
      def unrecorded_failure(error)
        @failures += 1
        Log.event("delivery_retry_unrecorded", error: describe(error))
        "retry"
      end

      # Someone else changed the delivery during the fetch. It must not stay claimed.
      def release(id)
        @db.execute("UPDATE inbox SET claimed_by = NULL, claimed_until = NULL WHERE id = ? AND claimed_by = ?", [id, @owner])
        nil
      end

      def claim_next
        @db.get_first_row(<<~SQL, [@owner, ShopifyLedger::Worker.lease(@config).ceil])
          UPDATE inbox SET claimed_by = ?, claimed_until = #{CLOCK} + ?
          WHERE id = (
            SELECT id FROM inbox
            WHERE processed = 0 AND parked_at IS NULL AND next_attempt_at <= #{CLOCK}
              AND (claimed_until IS NULL OR claimed_until <= #{CLOCK})
            ORDER BY id LIMIT 1
            FOR UPDATE SKIP LOCKED
          )
          RETURNING id, shop, order_id, attempts, requeues, webhook_id
        SQL
      end

      def defer(id, attempts, requeues, error)
        now = Time.now.to_i
        parked = attempts + 1 >= @config.max_attempts
        delay = ShopifyLedger::Worker.delay(attempts)
        # The attempts guard drops a stale failure after an operator retry, and
        # the owner guard after another worker took over an expired claim.
        values = [describe(error), delay, parked ? now : nil, now, id, attempts, requeues, @owner]
        updated = @db.execute(<<~SQL, values)
          UPDATE inbox SET attempts = attempts + 1, last_error = ?, next_attempt_at = #{CLOCK} + ?, parked_at = ?,
                           last_attempt_at = ?, claimed_by = NULL, claimed_until = NULL
          WHERE id = ? AND processed = 0 AND parked_at IS NULL AND attempts = ? AND requeues = ? AND claimed_by = ?
          RETURNING id
        SQL
        return release(id) if updated.empty?

        Log.event(parked ? "delivery_parked" : "delivery_retry", delivery: id, error: describe(error))
        parked ? "parked" : "retry"
      end
    end
  end
end
