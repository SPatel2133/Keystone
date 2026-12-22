require "minitest/autorun"
require_relative "../../lib/event_consumer/bundle"
require_relative "../../lib/shopify_ledger/reconciliation"
require_relative "../../lib/shopify_ledger/status"
require_relative "../support/shopify_scenarios"

# Situations that used to switch reconciliation off, or stop it for good.
class ShopifyReconciliationRecoveryTest < Minitest::Test
  include ShopifyFixture

  DAY = 86_400
  NOW = Time.utc(2026, 12, 1)

  def setup
    @saved = ENV.fetch("SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK", nil)
    ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] = "1"
  end

  def teardown
    @saved ? ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] = @saved : ENV.delete("SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK")
  end

  def config(run) = ShopifyLedger::Config.read(run.instance_variable_get(:@config_path))
  def reconcile(run, at) = ShopifyLedger::Reconciliation.new(config(run), clock: -> { at }).run(ALPHA)
  def health(run, at) = ShopifyLedger::Status.new(config(run), clock: -> { at }).report([ALPHA]).first
  def windows(run) = run.read("SELECT window_start, window_end FROM reconciliation_runs ORDER BY id")

  def test_a_clock_that_was_ahead_does_not_switch_reconciliation_off
    ShopifyFixture.run do |run|
      run.admin.page([ORDER])
      run.admin.order([ShopifyScenarios.sale])
      reconcile(run, NOW)
      reconcile(run, NOW + (30 * DAY))
      report = health(run, NOW + DAY)
      assert_equal "attention", report[:health]
      assert_match(/reconciliation checkpoint is \d+s in the future; check this machine's clock/, report[:reasons].join)

      # The webhook for this refund was missed while the clock was wrong.
      run.admin.order([ShopifyScenarios.sale, ShopifyScenarios.refund])
      before = run.admin.requests.size
      assert_equal (NOW + DAY).iso8601, reconcile(run, NOW + DAY)
      assert_operator run.admin.requests.size, :>, before
      assert_equal ShopifyScenarios::AFTER, run.summary
      # The scan restarts from the last window that had really ended.
      assert_equal [(NOW - 300).iso8601, (NOW + DAY).iso8601], windows(run).last
      assert_equal "ok", health(run, NOW + DAY)[:health]
    end
  end

  def test_an_order_that_cannot_be_recorded_is_set_aside_and_later_orders_are_still_repaired
    ShopifyFixture.run do |run|
      run.admin.page([ORDER, OTHER_ORDER])
      run.admin.order([ShopifyScenarios.sale], count: 2) # Shopify says two transactions but lists one.
      run.admin.order([ShopifyFixture.transaction("gid://shopify/OrderTransaction/9", "SALE", "9.00")], id: OTHER_ORDER)
      assert_equal NOW.iso8601, reconcile(run, NOW)
      assert_equal "9.00", run.summary.fetch("totals").first.fetch("net")
      assert_equal (NOW + DAY).iso8601, reconcile(run, NOW + DAY)
      assert_equal 2, windows(run).size

      parked = run.json("bin/shopify-deliveries", "list", ALPHA, "--state", "parked").fetch("deliveries")
      assert_equal [ORDER], parked.map { |delivery| delivery.fetch("order_id") }.uniq
      assert_match(/did not return a complete transaction list/, parked.first.fetch("last_error"))
      assert_match(/parked deliver/, health(run, NOW + DAY)[:reasons].join)

      run.admin.order([ShopifyScenarios.sale])
      parked.each { |delivery| run.json("bin/shopify-deliveries", "retry", ALPHA, delivery.fetch("webhook_id")) }
      run.json("bin/shopify-worker", "--drain")
      assert_equal "109.00", run.summary.fetch("totals").first.fetch("net")
      assert_equal "ok", health(run, NOW + DAY)[:health]
    end
  end

  def test_a_shop_wide_failure_still_stops_the_run_instead_of_parking_every_order
    ShopifyFixture.run do |run|
      run.admin.page([ORDER, OTHER_ORDER])
      [ORDER, OTHER_ORDER].each { |id| run.admin.arrange(ALPHA, "OrderPayments", id, { errors: "access denied" }, code: 403) }
      assert_raises(ShopifyLedger::Admin::Error) { reconcile(run, NOW) }
      assert_equal [[0]], run.read("SELECT COUNT(*) FROM inbox")
      assert_equal [["failed"]], run.read("SELECT status FROM reconciliation_runs")
    end
  end

  def test_an_outage_on_the_first_request_of_a_resume_keeps_the_saved_page
    ShopifyFixture.run do |run|
      run.admin.order([ShopifyScenarios.sale])
      run.admin.page([ORDER], next_cursor: "page-2")
      outage = { errors: [{ message: "down" }] }
      run.admin.arrange(ALPHA, "ReconcileOrders", "page-2", outage, code: 503)
      2.times { assert_raises(ShopifyLedger::Admin::Transient) { reconcile(run, NOW) } }
      assert_equal [["page-2", 1]], run.read("SELECT cursor, pages FROM reconciliation_runs")
      # A cursor Shopify refuses is different: it may have expired, so start again.
      run.admin.arrange(ALPHA, "ReconcileOrders", "page-2", { errors: "invalid cursor" }, code: 400)
      assert_raises(ShopifyLedger::Admin::Error) { reconcile(run, NOW) }
      assert_equal [[nil, 0]], run.read("SELECT cursor, pages FROM reconciliation_runs")
    end
  end

  def test_reconciliation_waits_for_a_busy_writer
    ShopifyFixture.run do |run|
      run.admin.page([ORDER])
      run.admin.order([ShopifyScenarios.sale])
      ShopifyLedger::Storage.new(run.database).connect { nil }
      locked = Queue.new
      holder = Thread.new do
        SQLite3::Database.new(run.database) do |db|
          db.execute("BEGIN IMMEDIATE")
          locked << true
          sleep 0.7
          db.execute("COMMIT")
        end
      end
      locked.pop
      assert_equal NOW.iso8601, reconcile(run, NOW)
      holder.join
    end
  end
end
