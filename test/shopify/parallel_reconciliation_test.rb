require "minitest/autorun"
require_relative "../../lib/event_consumer/bundle"
require_relative "../../lib/shopify_ledger/reconciliation"
require_relative "../support/shopify_scenarios"

# A page's orders are fetched worker_concurrency at a time and recorded in one
# transaction. Each case runs on SQLite, and again on PostgreSQL below.
module ParallelReconciliationCases
  include ShopifyFixture

  def setup
    @saved = ENV.fetch("SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK", nil)
    ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] = "1"
  end

  def teardown
    @saved ? ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] = @saved : ENV.delete("SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK")
  end

  def gid(number) = "gid://shopify/Order/#{number}"
  def sale(number, amount = "1.00") = ShopifyFixture.transaction("gid://shopify/OrderTransaction/#{number}", "SALE", amount)

  def body(number, transactions)
    { data: { order: { id: gid(number), transactions: transactions,
                       transactionsCount: { count: transactions.size, precision: "EXACT" } } } }
  end

  def arrange(run, number, transactions = [sale(number)], code: 200, &during)
    run.admin.arrange(ALPHA, "OrderPayments", gid(number), body(number, transactions), code: code, &during)
  end

  def reconciliation(run)
    config = ShopifyLedger::Config.read(run.instance_variable_get(:@config_path))
    ShopifyLedger::Reconciliation.new(config, store: store(run))
  end

  def fetched(run) = run.admin.requests.filter_map { |r| r["variables"]["id"] if r["operation"] == "OrderPayments" }
  def recorded(run) = rows(run, "SELECT transaction_id FROM transactions").map { |id, | Integer(id[/\d+\z/]) }.sort
  def progress(run) = rows(run, "SELECT status, pages, orders, cursor FROM reconciliation_runs ORDER BY id")
  def seen(run) = rows(run, "SELECT transaction_id FROM payment_events").map { |id, | Integer(id[/\d+\z/]) }.sort

  # Holds each fetch until `expected` of them are in flight, or gives up after a
  # while, and returns the most that ever were.
  def arrange_meeting(run, numbers, expected)
    lock = Mutex.new
    met = ConditionVariable.new
    in_flight = 0
    peak = [0]
    numbers.each do |number|
      arrange(run, number) do
        lock.synchronize do
          in_flight += 1
          peak[0] = [peak[0], in_flight].max
          met.broadcast
          met.wait(lock, 2) while peak[0] < expected
          in_flight -= 1
        end
      end
    end
    peak
  end

  def test_a_page_is_fetched_worker_concurrency_at_a_time
    ShopifyFixture.run do |run|
      run.configure(worker_concurrency: 3)
      run.admin.page([1, 2, 3, 4, 5, 6].map { |number| gid(number) })
      peak = arrange_meeting(run, 1..6, 3)
      reconciliation(run).run(ALPHA)
      assert_equal [3], peak
      assert_equal (1..6).to_a, recorded(run)
      assert_equal [["completed", 1, 6, nil]], progress(run)
    end
  end

  def test_orders_are_fetched_one_at_a_time_by_default
    ShopifyFixture.run do |run|
      run.admin.page([gid(1), gid(2)])
      peak = arrange_meeting(run, 1..2, 1)
      reconciliation(run).run(ALPHA)
      assert_equal [1], peak
      assert_equal [gid(1), gid(2)], fetched(run)
    end
  end

  def test_a_page_is_recorded_together_with_its_progress
    ShopifyFixture.run do |run|
      run.admin.page([gid(1), gid(2)], next_cursor: "p2")
      run.admin.page([], after: "p2")
      arrange(run, 1)
      during = nil
      arrange(run, 2) { during = [recorded(run), progress(run)] }
      reconciliation(run).run(ALPHA)
      assert_equal [[], [["running", 0, 0, nil]]], during
      assert_equal [1, 2], recorded(run)
    end
  end

  def test_an_order_that_cannot_be_recorded_leaves_the_rest_of_its_page
    ShopifyFixture.run do |run|
      run.admin.page([gid(1)])
      arrange(run, 1)
      reconciliation(run).run(ALPHA)

      # Order 3 reports a new payment and then contradicts one already recorded.
      run.admin.page([gid(2), gid(3), gid(4)])
      arrange(run, 2)
      arrange(run, 3, [sale(3), sale(1, "999.00")])
      arrange(run, 4)
      subject = reconciliation(run)
      subject.run(ALPHA)
      assert_equal 1, subject.parked_orders
      assert_equal [1, 2, 4], recorded(run)
      assert_equal [1, 2, 4], seen(run), "nothing of the refused order remains"
      assert_equal [[gid(3)]], rows(run, "SELECT order_id FROM inbox WHERE parked_at IS NOT NULL")
      assert_equal "completed", progress(run).last.first
    end
  end

  INTERNAL_ERROR = { data: nil, errors: [{ message: "Internal error", extensions: { code: "INTERNAL_SERVER_ERROR" } }] }.freeze
  DENIAL = { errors: [{ message: "Access denied", extensions: { code: "ACCESS_DENIED" } }] }.freeze

  def refuse(run, number, answer = INTERNAL_ERROR, &during)
    run.admin.arrange(ALPHA, "OrderPayments", gid(number), answer, &during)
  end

  def test_an_order_that_only_gets_internal_errors_is_left_to_the_workers
    ShopifyFixture.run do |run|
      run.admin.page([gid(1), gid(2), gid(3)])
      refuse(run, 1)
      [2, 3].each { |number| arrange(run, number) }
      subject = reconciliation(run)
      subject.run(ALPHA)
      assert_equal [2, 3], recorded(run)
      assert_equal({ queued_orders: 1 }, subject.leftovers)
      assert_equal [["completed", 1, 3, nil]], progress(run)
      assert_equal [[gid(1), 0, nil]], rows(run, "SELECT order_id, processed, parked_at FROM inbox")
    end
  end

  # An outage looks the same, so the page is tried again before it is passed.
  def test_a_page_of_internal_errors_is_passed_only_after_several_tries
    ShopifyFixture.run do |run|
      tries = ShopifyLedger::Reconciliation::PATIENCE
      run.admin.page([gid(1)])
      seen = 0
      refuse(run, 1) { run.admin.page([]) if (seen += 1) == tries }
      (tries - 1).times { assert_raises(ShopifyLedger::Admin::InternalError) { reconciliation(run).run(ALPHA) } }
      assert_empty rows(run, "SELECT id FROM inbox")
      reconciliation(run).run(ALPHA)
      assert_equal [[gid(1), nil]], rows(run, "SELECT order_id, parked_at FROM inbox")
      assert_equal [["completed", 1, 1, nil], ["completed", 1, 0, nil]], progress(run)
    end
  end

  def test_a_shop_that_denies_access_is_never_blamed_on_its_orders
    ShopifyFixture.run do |run|
      run.admin.page([gid(1), gid(2)])
      [1, 2].each { |number| refuse(run, number, DENIAL) }
      (ShopifyLedger::Reconciliation::PATIENCE + 1).times do
        assert_raises(ShopifyLedger::Admin::Error) { reconciliation(run).run(ALPHA) }
      end
      assert_empty rows(run, "SELECT id FROM inbox")
      assert_equal "failed", progress(run).last.first
    end
  end

  # Two reconcilers share one window. The slower one must not send the next run
  # back over pages that are already done.
  def test_a_slower_reconciler_does_not_move_the_saved_page_back
    ShopifyFixture.run do |run|
      run.admin.page([gid(1)], next_cursor: "page-2")
      run.admin.page([gid(2)], after: "page-2", next_cursor: "page-3")
      run.admin.arrange(ALPHA, "ReconcileOrders", "page-3", { errors: [{ message: "down" }] }, code: 503)
      arrange(run, 2)
      overtaken = false
      arrange(run, 1) do
        next if overtaken

        overtaken = true
        begin
          reconciliation(run).run(ALPHA)
        rescue ShopifyLedger::Admin::Transient
          # It passed pages 1 and 2 before page 3 failed. Now page 2 fails too.
          run.admin.arrange(ALPHA, "ReconcileOrders", "page-2", { errors: [{ message: "down" }] }, code: 503)
        end
      end
      assert_raises(ShopifyLedger::Admin::Transient) { reconciliation(run).run(ALPHA) }
      assert_equal [["failed", 2, 2, "page-3"]], progress(run)
    end
  end

  def test_a_temporary_failure_keeps_what_arrived_without_passing_the_page
    ShopifyFixture.run do |run|
      run.configure(worker_concurrency: 3)
      run.admin.page([gid(1), gid(2), gid(3)])
      arrange_meeting(run, [1, 3], 2)
      arrange(run, 2, code: 503) { sleep 0.2 }
      assert_raises(ShopifyLedger::Admin::Transient) { reconciliation(run).run(ALPHA) }
      assert_equal [1, 3], recorded(run)
      assert_equal [["failed", 0, 0, nil]], progress(run)
      assert_empty rows(run, "SELECT * FROM checkpoints")

      arrange(run, 2)
      reconciliation(run).run(ALPHA)
      assert_equal [1, 2, 3], recorded(run)
      assert_equal ["completed", 1, 3, nil], progress(run).first
    end
  end

  def test_no_further_order_is_fetched_after_a_temporary_failure
    ShopifyFixture.run do |run|
      run.admin.page([gid(1), gid(2), gid(3)])
      arrange(run, 1)
      arrange(run, 2, code: 503)
      arrange(run, 3)
      assert_raises(ShopifyLedger::Admin::Transient) { reconciliation(run).run(ALPHA) }
      assert_equal [gid(1), gid(2)], fetched(run)
      assert_equal [1], recorded(run)
    end
  end
end

class ShopifyParallelReconciliationTest < Minitest::Test
  include ParallelReconciliationCases

  def store(_run) = nil

  def rows(run, sql) = run.read(sql)
end

class ShopifyPostgresParallelReconciliationTest < Minitest::Test
  include ParallelReconciliationCases

  URL = ENV["SHOPIFY_LEDGER_POSTGRES_URL"]

  # A schema of its own, since test files run at the same time.
  def setup
    skip "set SHOPIFY_LEDGER_POSTGRES_URL to run the PostgreSQL tests" unless URL
    super
    require_relative "../../lib/shopify_ledger/postgres"
    @schema = ShopifyLedger::Postgres.scratch_schema_name
    admin = ShopifyLedger::Postgres::Database.new(URL)
    admin.execute("CREATE SCHEMA #{@schema}")
    admin.close
    url = ShopifyLedger::Postgres.scratch_url(URL, @schema)
    @db = ShopifyLedger::Postgres::Database.new(url).migrate
    # The fake Admin API's threads look at the tables while the ledger writes.
    @observer = ShopifyLedger::Postgres::Database.new(url)
    @observing = Mutex.new
  end

  def teardown
    return unless @db

    @db.execute("DROP SCHEMA #{@schema} CASCADE")
    [@db, @observer].each(&:close)
    super
  end

  def store(_run) = ShopifyLedger::Postgres::Store.new(@db)

  # PostgreSQL cannot store a NUL byte, which the driver reports as an
  # ArgumentError. That is this order's fault, not the run's.
  def test_an_order_the_database_refuses_leaves_the_rest_of_its_page
    ShopifyFixture.run do |run|
      run.admin.page([1, 2, 3].map { |number| gid(number) })
      [1, 3].each { |number| arrange(run, number) }
      arrange(run, 2, [ShopifyFixture.transaction("gid://shopify/OrderTransaction/2", "SALE", "1.00", parent: "bad\u0000parent")])
      reconciler = reconciliation(run)
      reconciler.run(ALPHA)
      assert_equal [1, 3], recorded(run)
      assert_equal 1, reconciler.parked_orders
      assert_equal [["completed", 1, 3, nil]], progress(run)
      assert_equal [[gid(2)]], rows(run, "SELECT order_id FROM inbox WHERE parked_at IS NOT NULL")
    end
  end

  def rows(_run, sql) = @observing.synchronize { @observer.execute(sql) }
end
