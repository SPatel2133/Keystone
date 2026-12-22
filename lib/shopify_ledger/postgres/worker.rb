require "securerandom"
require_relative "../worker"

module ShopifyLedger
  module Postgres
    class Worker
      # Leases and backoffs are compared between machines, so both come from the
      # one clock they share.
      CLOCK = "floor(extract(epoch from clock_timestamp()))::bigint".freeze

      # The suffix tells this process from an earlier one, or a second one,
      # given the same name.
      def initialize(config, db, owner: "#{Socket.gethostname}:#{Process.pid}")
        @config = config
        @db = db
        @owner = "#{owner}:#{SecureRandom.hex(4)}"
      end

      def drain
        counts = { "processed" => 0, "retry" => 0, "parked" => 0 }
        loop do
          outcome = run_once
          return counts.merge("status" => "idle") if outcome == "idle"

          counts[outcome] += 1
        end
      end

      def run_once(before_commit: nil, after_commit: nil)
        claim = claim_next or return "idle"
        id, shop, order_id, attempts, requeues, webhook_id = claim
        fence = @db.get_first_value("SELECT MAX(id) FROM inbox WHERE shop = ? AND order_id = ?", [shop, order_id])
        raise Admin::Error, "Delivery shop is no longer configured" unless @config.shop?(shop)

        entries = Payments.entries(Admin.new(@config, shop).order_transactions(order_id))
        applied = @db.transaction do |db|
          # Lock every same-order row this completion may touch, in id order, so
          # concurrent completions of one order queue instead of deadlocking.
          db.execute("SELECT id FROM inbox WHERE shop = ? AND order_id = ? AND id <= ? ORDER BY id FOR UPDATE",
                     [shop, order_id, fence])
          next false unless db.get_first_value("SELECT processed FROM inbox WHERE id = ? AND processed = 0 AND parked_at IS NULL",
                                               [id]) == 0

          Payments.apply(db, shop, order_id, entries, source: "delivery:#{webhook_id}")
          now = Time.now.to_i
          db.execute(<<~SQL, [now, now, shop, order_id, fence])
            UPDATE inbox SET processed = 1, processed_at = ?, last_attempt_at = ?, last_error = NULL,
                             claimed_by = NULL, claimed_until = NULL
            WHERE shop = ? AND order_id = ? AND processed = 0 AND parked_at IS NULL AND id <= ?
          SQL
          before_commit&.call
          true
        end
        if applied
          after_commit&.call
          "processed"
        else
          run_once(before_commit: before_commit, after_commit: after_commit)
        end
      rescue Admin::Error, Payments::Error => error
        # A stale failure is dropped; take the next claim, as the SQLite worker does.
        defer(id, attempts, requeues, error) || run_once(before_commit: before_commit, after_commit: after_commit)
      end

      private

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
        values = [error.message, delay, parked ? now : nil, now, id, attempts, requeues, @owner]
        updated = @db.execute(<<~SQL, values)
          UPDATE inbox SET attempts = attempts + 1, last_error = ?, next_attempt_at = #{CLOCK} + ?, parked_at = ?,
                           last_attempt_at = ?, claimed_by = NULL, claimed_until = NULL
          WHERE id = ? AND processed = 0 AND parked_at IS NULL AND attempts = ? AND requeues = ? AND claimed_by = ?
          RETURNING id
        SQL
        if updated.empty?
          @db.execute("UPDATE inbox SET claimed_by = NULL, claimed_until = NULL WHERE id = ? AND claimed_by = ?", [id, @owner])
          return
        end

        Log.event(parked ? "delivery_parked" : "delivery_retry", delivery: id, error: "#{error.class}: #{error.message}")
        parked ? "parked" : "retry"
      end
    end
  end
end
