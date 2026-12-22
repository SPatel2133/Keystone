require "securerandom"
require_relative "../parallel_worker"

module ShopifyLedger
  module Postgres
    # The PostgreSQL side of ParallelWorker. Claims are leases, because a PID
    # means nothing on another host. Each finished fetch is recorded in its own
    # transaction: one holding several orders' payment rows could deadlock with
    # another worker or with reconciliation.
    #
    # Shop turns and worker_shop_concurrency are kept by each process for itself.
    class Worker < ParallelWorker
      # Leases and backoffs are compared between machines, so both come from the
      # one clock they share.
      CLOCK = "floor(extract(epoch from clock_timestamp()))::bigint".freeze
      ELIGIBLE = "processed = 0 AND parked_at IS NULL AND next_attempt_at <= #{CLOCK} " \
                 "AND (claimed_until IS NULL OR claimed_until <= #{CLOCK})".freeze
      NEXT_SHOP = "SELECT MIN(shop) FROM inbox WHERE processed = 0 AND parked_at IS NULL AND shop > ?".freeze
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
        super(config)
        @db = db
        @owner = "#{owner}:#{SecureRandom.hex(4)}"
        @failures = 0
      end

      private

      def storage_errors = [PG::Error]
      def describe(error) = "#{error.class}: #{error.message}".scrub.delete("\u0000")
      def halted? = @failures >= FAILURE_LIMIT

      def open_step
        @failures = 0
      end

      alias open_session open_step

      # A drain that is interrupted hands back what it had claimed, so another
      # worker need not wait for the leases to lapse.
      def close_session
        return if @in_flight.empty?

        ids = @in_flight.keys
        with_retries do
          @db.execute("UPDATE inbox SET claimed_by = NULL, claimed_until = NULL " \
                      "WHERE claimed_by = ? AND id IN (#{(["?"] * ids.size).join(", ")})", [@owner, *ids])
        end
      rescue PG::Error => error
        storage_error(error)
      end

      def transaction
        with_retries { @db.transaction { |db| yield db } }
      end

      def exchange(finished)
        outcomes = finished.map { |answer| settle(*answer) }
        claimed = begin
          transaction { |db| yield db, outcomes.compact.size }
        rescue PG::Error => error
          # What was just recorded stays counted, and running fetches still finish.
          storage_error(error)
          @failures = FAILURE_LIMIT
          []
        end
        [outcomes, claimed]
      end

      def oldest_shop(db, _now) = db.get_first_value("SELECT shop FROM inbox WHERE #{ELIGIBLE} ORDER BY id LIMIT 1")

      def shop_after(db, shop) = db.get_first_value(NEXT_SHOP, [shop]) || db.get_first_value(NEXT_SHOP, [""])

      # Selects and claims in one statement. SKIP LOCKED passes over rows that
      # another worker is claiming at this moment.
      def take(db, shop, _now, others, orders)
        db.get_first_row(<<~SQL, [@owner, self.class.lease(@config).ceil, shop, *orders])
          UPDATE inbox SET claimed_by = ?, claimed_until = #{CLOCK} + ?
          WHERE id = (
            SELECT id FROM inbox
            WHERE shop = ? AND #{ELIGIBLE}#{others}
            ORDER BY id LIMIT 1
            FOR UPDATE SKIP LOCKED
          )
          RETURNING #{COLUMNS}
        SQL
      end

      def mark(_db, _delivery, _now) = nil

      def process(delivery, before_commit, after_commit)
        entries, error = fetch(delivery)
        note_health(delivery.shop, error)
        outcome = record(delivery, entries, error, before_commit)
        return unless outcome

        after_commit&.call if outcome.status == "processed"
        report(outcome)
        outcome.status
      end

      def settle(delivery, entries, error)
        note_health(delivery.shop, error)
        record(delivery, entries, error)
      end

      # Records one finished fetch. Returns nil when there was nothing to record
      # because another worker or an operator changed the delivery first.
      def record(delivery, entries, error, before_commit = nil)
        raise error if error

        recorded = with_retries { complete(delivery, entries, before_commit) }
        return unless recorded

        @failures = 0
        Outcome.new("processed", delivery, *recorded)
      rescue Admin::Error, Payments::Error => failure
        failed(delivery, failure)
      rescue PG::Error => failure
        data_error?(failure) ? failed(delivery, failure) : postpone(delivery, failure)
      rescue ArgumentError => failure
        # The driver refuses a NUL byte before PostgreSQL sees it.
        raise unless failure.message.include?("null byte")

        failed(delivery, failure)
      end

      # Records the order's payments and completes its deliveries. Returns the
      # numbers of new payments and of other deliveries completed, or nil when
      # another worker already finished this delivery or an operator parked it.
      def complete(delivery, entries, before_commit)
        id, shop, order_id = delivery.to_a
        @db.transaction do |db|
          # Lock every same-order row this completion may touch, in id order, so
          # concurrent completions of one order queue instead of deadlocking.
          db.execute("SELECT id FROM inbox WHERE shop = ? AND order_id = ? AND id <= ? ORDER BY id FOR UPDATE",
                     [shop, order_id, delivery.fence])
          next unless db.get_first_value(<<~SQL, [id, shop, delivery.webhook_id])
            SELECT 1 FROM inbox WHERE id = ? AND shop = ? AND webhook_id = ? AND processed = 0 AND parked_at IS NULL
          SQL

          recorded = Payments.apply(db, shop, order_id, entries, source: "delivery:#{delivery.webhook_id}")
          now = Time.now.to_i
          completed = db.execute(<<~SQL, [now, now, shop, order_id, delivery.fence])
            UPDATE inbox SET processed = 1, next_attempt_at = 0, processed_at = ?, last_attempt_at = ?,
                             last_error = NULL, claimed_by = NULL, claimed_until = NULL
            WHERE shop = ? AND order_id = ? AND processed = 0 AND parked_at IS NULL AND id <= ?
            RETURNING id
          SQL
          before_commit&.call
          [recorded, completed.size - 1]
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

      # The delivery's own fault: use up an attempt.
      def failed(delivery, error)
        @failures = 0
        status = with_retries { defer(delivery, error) }
        status && Outcome.new(status, delivery, nil, nil, error)
      rescue PG::Error => unrecorded
        unrecorded_failure(delivery, unrecorded)
      end

      def defer(delivery, error)
        attempts = delivery.attempts
        parked = attempts + 1 >= @config.max_attempts
        now = Time.now.to_i
        # The attempts guard drops a stale failure after an operator retry, and
        # the owner guard after another worker took over an expired claim.
        values = [describe(error), self.class.delay(attempts), parked ? now : nil, now,
                  delivery.id, attempts, delivery.requeues, @owner]
        updated = @db.execute(<<~SQL, values)
          UPDATE inbox SET attempts = attempts + 1, last_error = ?, next_attempt_at = #{CLOCK} + ?, parked_at = ?,
                           last_attempt_at = ?, claimed_by = NULL, claimed_until = NULL
          WHERE id = ? AND processed = 0 AND parked_at IS NULL AND attempts = ? AND requeues = ? AND claimed_by = ?
          RETURNING id
        SQL
        return release(delivery) if updated.empty?

        parked ? "parked" : "retry"
      end

      # Backs the delivery off without using up an attempt.
      def postpone(delivery, error)
        @failures += 1
        values = [describe(error), self.class.delay(delivery.attempts), Time.now.to_i,
                  delivery.id, delivery.requeues, @owner]
        updated = with_retries do
          @db.execute(<<~SQL, values)
            UPDATE inbox SET last_error = ?, next_attempt_at = #{CLOCK} + ?, last_attempt_at = ?,
                             claimed_by = NULL, claimed_until = NULL
            WHERE id = ? AND processed = 0 AND parked_at IS NULL AND requeues = ? AND claimed_by = ?
            RETURNING id
          SQL
        end
        return release(delivery) if updated.empty?

        Outcome.new("retry", delivery, nil, nil, error)
      rescue PG::Error => unrecorded
        unrecorded_failure(delivery, unrecorded)
      end

      # The claim lapses by itself, and the delivery is fetched again.
      def unrecorded_failure(delivery, error)
        @failures += 1
        Log.event("delivery_retry_unrecorded", error: describe(error))
        Outcome.new("retry", delivery, nil, nil, error)
      end

      # Someone else changed the delivery during the fetch. It must not stay claimed.
      def release(delivery)
        @db.execute("UPDATE inbox SET claimed_by = NULL, claimed_until = NULL WHERE id = ? AND claimed_by = ?",
                    [delivery.id, @owner])
        nil
      end
    end
  end
end
