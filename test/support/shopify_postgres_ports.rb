require "minitest/mock"
require_relative "shopify_postgres_port"

# The SQLite tests, run against PostgreSQL. postgres_test.rb loads this, because
# the two share one database and test files run at the same time.
#
# Loading a test file would also run
# its SQLite tests a second time, so those classes are dropped again unless
# something else had loaded them.
def port_source(file, class_name)
  loaded = Object.const_defined?(class_name)
  require_relative "../shopify/#{file}"
  original = Object.const_get(class_name)
  Minitest::Runnable.runnables.delete(original) unless loaded
  original
end

ShopifyPostgresConcurrentWorkerTest = ShopifyPostgresPort.port(
  port_source("concurrent_worker_test", :ShopifyConcurrentWorkerTest)
) do
  # A killed worker's claims are leases here, so time has to pass before
  # another worker may take them.
  def test_a_worker_killed_mid_fetch_leaves_every_delivery_recoverable
    ShopifyFixture.run do |run|
      run.configure(worker_concurrency: 8, worker_shop_concurrency: 8)
      numbers = (1000...1030).to_a
      track(run, ShopifyFixture::ALPHA, numbers, delay: 0.1)
      queue(run, ShopifyFixture::ALPHA, numbers)
      stdin, stdout, stderr, waiter = run.spawn("bin/shopify-worker", "--drain")
      stdin.close
      deadline = Time.now + 8
      sleep 0.005 until processed(run, ShopifyFixture::ALPHA).positive? || Time.now > deadline
      Process.kill("KILL", waiter.pid)
      waiter.value
      [stdout, stderr].each(&:read)
      done = processed(run, ShopifyFixture::ALPHA)
      assert_operator done, :<, 30
      assert_equal [[done]], run.read("SELECT COUNT(*) FROM transactions")
      assert_operator run.read("SELECT COUNT(claimed_by) FROM inbox").first.first, :>, 0

      run.read("UPDATE inbox SET claimed_until = 0 WHERE processed = 0")
      run.json("bin/shopify-worker", "--drain")
      assert_equal [[30, 0]], run.read("SELECT SUM(processed), COUNT(claimed_by) FROM inbox")
      assert_equal "30.00", run.summary.fetch("totals").first.fetch("net")
    end
  end
end

ShopifyPostgresDrainTest = ShopifyPostgresPort.port(
  port_source("drain_test", :ShopifyDrainTest),
  # SQLite's file lock, its in-process worker class, PID claims and command usage.
  except: %i[test_busy_payment_write_does_not_consume_an_attempt test_drain_stops_after_the_requested_outcome
             test_claim_of_a_dead_process_is_taken_over_but_a_live_claim_is_respected test_worker_rejects_bad_drain_arguments]
)

# The rest, without the tests that build SQLite objects in the test process or
# depend on SQLite's file, locks, triggers or PID claims. postgres_test.rb covers
# leases, crashes and lock waits for PostgreSQL.
{
  "operations_test" => [:ShopifyOperationsTest, []],
  "operations_edge_test" => [:ShopifyOperationsEdgeTest, []],
  "operations_race_test" => [:ShopifyOperationsRaceTest, %i[test_delivery_retry_refuses_a_row_that_became_processed_after_read]],
  "ledger_test" => [:ShopifyLedgerTest, %i[test_before_commit test_after_commit test_webhook_write_lock_returns_retryable_error
                                           test_worker_rolls_back_ledger_when_processing_flag_write_fails]],
  "payment_domain_test" => [:ShopifyPaymentDomainTest, %i[test_stale_unknown_payment_event_read_does_not_overwrite_success
                                                          test_rows_from_the_previous_schema_gain_presentment_money_without_changing_amounts]],
  # The PostgreSQL status command takes several shops; see the override below.
  "status_test" => [:ShopifyStatusTest, %i[test_status_surfaces_unreadable_totals_and_rejects_bad_arguments]],
  "audit_test" => [:ShopifyAuditTest, []],
  # The PostgreSQL status command takes several shops, so this usage check differs.
  "fleet_test" => [:ShopifyFleetTest, %i[test_status_exposes_prometheus_counts_without_money]],
  "recovery_regression_test" => [:ShopifyRecoveryRegressionTest, []],
  "isolation_regression_test" => [:ShopifyCurrencyTest, []],
  "webhook_identity_test" => [:WebhookIdentityTest, []],
  "api_resilience_test" => [:ShopifyApiResilienceTest, []],
  "resumable_reconciliation_test" => [:ShopifyResumableReconciliationTest, %i[test_final_page_progress_resumes_without_refetching_orders]]
}.each do |file, (name, except)|
  Object.const_set("ShopifyPostgres#{name.to_s.delete_prefix("Shopify")}Port",
                   ShopifyPostgresPort.port(port_source(file, name), except: except))
end

class ShopifyPostgresStatusTestPort
  def test_status_surfaces_unreadable_totals_and_rejects_an_unknown_shop
    ShopifyFixture.run do |run|
      assert_empty run.summary.fetch("totals")
      run.read("INSERT INTO transactions (shop, transaction_id, order_id, currency, kind, amount) VALUES (?, ?, ?, ?, ?, ?)",
               [ShopifyFixture::ALPHA, "gid://shopify/OrderTransaction/9", ShopifyFixture::ORDER, "CASH", "SALE", "1.00"])
      shops, code = status(run, ShopifyFixture::ALPHA)
      assert_equal 2, code
      assert_match(/currency/, shops.first.fetch("totals_error"))
      assert_equal 1, shops.first.fetch("transactions").fetch("unknown_source")

      stdout, stderr, process = run.command("bin/shopify-status", "unknown.myshopify.com")
      assert_equal 1, process.exitstatus
      assert_empty stdout
      assert_match(/ArgumentError/, stderr)
    end
  end
end

# The group commit tests, with the gate on the inbox's write instead of on the
# SQLite file.
class ShopifyPostgresGroupCommitTest < port_source("group_commit_test", :GroupCommitTest)
  class ObservedInbox < ShopifyLedger::Postgres::Inbox
    attr_reader :connections
    attr_accessor :gate, :failure

    private

    def write(batch)
      @connections = (@connections || 0) + 1
      gate&.pop if @connections == 1
      raise failure if failure && @connections > 1

      super
    end
  end

  URL = ShopifyPostgresPort::URL

  def setup
    skip "set SHOPIFY_LEDGER_POSTGRES_URL to run the PostgreSQL tests" unless URL
    @db = ShopifyLedger::Postgres::Database.new(URL)
    @db.execute("DROP TABLE IF EXISTS #{ShopifyLedger::Postgres::TABLES.join(', ')}")
    open_inbox
  end

  def teardown
    @db&.close
    [@inbox, @other].compact.each(&:close)
  end

  def open_inbox(**options)
    @inbox&.close
    @inbox = @storage = ObservedInbox.new(URL, **options)
    @storage.gate = Queue.new
  end

  def stored = @db.execute("SELECT webhook_id FROM inbox ORDER BY id").flatten

  def test_the_size_of_each_stored_group_is_reported
    sizes = []
    open_inbox(on_group: ->(size) { sizes << size })
    grouped(*Array.new(20) { |index| -> { receive("d#{index}") } })
    assert_equal [1, 20], sizes
  end

  def test_data_postgres_cannot_store_fails_only_its_own_request
    results = grouped(-> { receive("bad\u0000id") }, -> { receive("good") }, -> { receive("first", order: "gid://shopify/Order/2") })
    assert_equal [ArgumentError, TrueClass, ShopifyLedger::Inbox::IdentityConflict], results.map(&:class)
    assert_equal %w[first good], stored
  end

  def test_the_first_of_two_conflicting_deliveries_in_a_group_is_the_one_stored
    results = grouped(-> { receive("same", order: "gid://shopify/Order/7") },
                      -> { wait_until { @inbox.instance_variable_get(:@pending).size == 1 }
                           receive("same", order: "gid://shopify/Order/3") })
    assert_equal [true, ShopifyLedger::Inbox::IdentityConflict], [results[0], results[1].class]
    assert_equal [["gid://shopify/Order/7"]], @db.execute("SELECT order_id FROM inbox WHERE webhook_id = 'same'")
  end

  # Requests that queue behind a locked table share one wait. One at a time,
  # twenty of them would take twenty lock timeouts.
  def test_every_request_waiting_on_a_locked_table_is_answered_together
    @inbox.gate = nil
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    results = @db.transaction do |db|
      db.execute("LOCK TABLE inbox IN ACCESS EXCLUSIVE MODE")
      Array.new(20) do |index|
        Thread.new do
          receive("d#{index}")
        rescue PG::Error => error
          error
        end
      end.map(&:value)
    end
    assert_equal [PG::LockNotAvailable] * 20, results.map(&:class)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 12
    assert_equal true, receive("after")
  end

  def test_two_servers_storing_the_same_deliveries_in_opposite_order_do_not_deadlock
    @inbox.gate = nil
    @other = ShopifyLedger::Postgres::Inbox.new(URL)
    ids = Array.new(400) { |index| "d#{index}" }
    stored_counts = [[@inbox, ids], [@other, ids.reverse]].map do |inbox, order|
      Array.new(8) do |sender|
        Thread.new do
          order.each_slice(8).count do |slice|
            inbox.receive(shop: "a", webhook_id: slice.fetch(sender), topic: "orders/updated", order_id: "gid://shopify/Order/1")
          end
        end
      end.sum(&:value)
    end
    assert_equal 400, stored_counts.sum
    assert_equal 400, stored.size
  end
end
