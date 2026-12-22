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
  # The command reports bad settings as usage errors, with exit status 64.
  def test_limit_counts_running_fetches_and_bad_settings_are_rejected
    ShopifyFixture.run do |run|
      run.configure(worker_concurrency: 8, worker_shop_concurrency: 8)
      track(run, ShopifyFixture::ALPHA, (1..9).to_a, delay: 0)
      queue(run, ShopifyFixture::ALPHA, (1..9))
      assert_equal({ "processed" => 5, "retry" => 0, "parked" => 0, "status" => "limit" },
                   run.json("bin/shopify-worker", "--drain", "--limit", "5"))
      assert_equal 5, run.admin.requests.size
      [{ worker_concurrency: 0 }, { worker_concurrency: 65 }, { worker_concurrency: 2, worker_shop_concurrency: 3 }].each do |bad|
        run.configure(**bad)
        _stdout, stderr, status = run.command("bin/shopify-worker", "--drain")
        assert_equal 64, status.exitstatus
        assert_match(/worker_(shop_)?concurrency must be/, stderr)
      end
    end
  end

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
