require "minitest/autorun"
require_relative "../../lib/event_consumer/bundle"
require_relative "../../lib/shopify_ledger/worker"
require_relative "../support/shopify_scenarios"

class ShopifyConcurrentWorkerTest < Minitest::Test
  include ShopifyFixture

  IDLE = { "retry" => 0, "parked" => 0, "status" => "idle" }.freeze

  def order(number) = "gid://shopify/Order/#{number}"
  def sale(number, amount = "1.00") = ShopifyFixture.transaction("gid://shopify/OrderTransaction/#{number}", "SALE", amount)

  def body(number, transactions = [sale(number)])
    { data: { order: { id: order(number), transactions: transactions,
                       transactionsCount: { count: transactions.size, precision: "EXACT" } } } }
  end

  def queue(run, shop, numbers, prefix: "w")
    run.with_endpoint do
      numbers.each do |number|
        code = run.deliver("#{prefix}-#{number}", shop: shop, payload: { id: number, admin_graphql_api_id: order(number) })
        assert_equal 200, code
      end
    end
  end

  # Tracks how many fetches overlap, overall and per order.
  def track(run, shop, numbers, delay: 0.05)
    lock = Mutex.new
    running = []
    peak = { all: 0, same_order: 0 }
    numbers.uniq.each do |number|
      run.admin.arrange(shop, "OrderPayments", order(number), body(number)) do
        lock.synchronize do
          running << number
          peak[:all] = [peak[:all], running.size].max
          peak[:same_order] = [peak[:same_order], running.count(number)].max
        end
        sleep delay
        lock.synchronize { running.delete_at(running.index(number)) }
      end
    end
    peak
  end

  def processed(run, shop) = run.read("SELECT COUNT(*) FROM inbox WHERE shop = ? AND processed = 1", [shop]).first.first

  def test_one_process_fetches_in_parallel_and_records_each_payment_once
    ShopifyFixture.run do |run|
      run.configure(worker_concurrency: 8, worker_shop_concurrency: 8)
      numbers = (1000...1040).to_a
      peak = track(run, ALPHA, numbers)
      queue(run, ALPHA, numbers)
      assert_equal IDLE.merge("processed" => 40), run.json("bin/shopify-worker", "--drain")
      assert_equal 40, run.admin.requests.size
      assert_operator peak[:all], :>, 4
      assert_operator peak[:all], :<=, 8
      assert_equal "40.00", run.summary.fetch("totals").first.fetch("net")
      assert_equal [[40, 0]], run.read("SELECT SUM(processed), COUNT(claimed_by) FROM inbox")
    end
  end

  def test_one_order_is_never_fetched_twice_at_the_same_time
    ShopifyFixture.run do |run|
      run.configure(worker_concurrency: 8, worker_shop_concurrency: 8)
      peak = track(run, ALPHA, [1000, 1001])
      6.times { |update| queue(run, ALPHA, [1000, 1001], prefix: "u#{update}") }
      run.json("bin/shopify-worker", "--drain")
      assert_equal 1, peak[:same_order]
      # Every update was committed before the first fetch, which answers them all.
      assert_equal 2, run.admin.requests.size
      assert_equal 12, processed(run, ALPHA)
    end
  end

  def test_an_unresponsive_shop_does_not_hold_up_another_shop
    ShopifyFixture.run do |run|
      run.configure(worker_concurrency: 4)
      healthy_done = Queue.new
      stuck = (1..6).to_a
      stuck.each do |number|
        # The outage ends only after the healthy shop has finished, so a worker
        # that waits for these fetches first would never complete the test.
        run.admin.arrange(ALPHA, "OrderPayments", order(number), body(number)) { healthy_done.pop }
      end
      queue(run, ALPHA, stuck)
      healthy = (1000...1020).to_a
      healthy.each { |number| run.admin.arrange(BETA, "OrderPayments", order(number), body(number)) }
      queue(run, BETA, healthy)

      stdin, stdout, stderr, waiter = run.spawn("bin/shopify-worker", "--drain")
      stdin.close
      deadline = Time.now + 8
      sleep 0.02 until processed(run, BETA) == 20 || Time.now > deadline
      assert_equal 20, processed(run, BETA)
      assert_equal 0, processed(run, ALPHA)
      healthy_done.close
      assert waiter.value.success?, stderr.read
      assert_equal 26, JSON.parse(stdout.read).fetch("processed")
    end
  end

  def test_a_delivery_that_arrives_during_a_slow_fetch_does_not_wait_for_it
    ShopifyFixture.run do |run|
      run.configure(worker_concurrency: 4)
      release = Queue.new
      run.admin.arrange(ALPHA, "OrderPayments", order(1), body(1)) { release.pop }
      run.admin.arrange(BETA, "OrderPayments", order(2), body(2))
      queue(run, ALPHA, [1])
      stdin, stdout, stderr, waiter = run.spawn("bin/shopify-worker", "--drain")
      stdin.close
      deadline = Time.now + 8
      sleep 0.02 until run.admin.requests.size == 1 || Time.now > deadline
      queue(run, BETA, [2])
      sleep 0.02 until processed(run, BETA) == 1 || Time.now > deadline
      assert_equal [0, 1], [processed(run, ALPHA), processed(run, BETA)]
      release.close
      assert waiter.value.success?, stderr.read
      assert_equal 2, JSON.parse(stdout.read).fetch("processed")
    end
  end

  def test_a_failing_shop_drops_to_one_slot_until_it_recovers
    ShopifyFixture.run do |run|
      run.configure(worker_concurrency: 4, worker_shop_concurrency: 4)
      lock = Mutex.new
      running = 0
      after_first_failure = 0
      failures = 0
      (1..12).each do |number|
        run.admin.arrange(ALPHA, "OrderPayments", order(number), { errors: [{ message: "down" }] }, code: 503) do
          lock.synchronize do
            running += 1
            after_first_failure = [after_first_failure, running].max if failures >= 4
          end
          sleep 0.05
          lock.synchronize { running -= 1; failures += 1 }
        end
      end
      queue(run, ALPHA, (1..12))
      result = run.json("bin/shopify-worker", "--drain", success: false)
      assert_equal 12, result.fetch("retry")
      assert_equal 1, after_first_failure
    end
  end

  def test_shops_take_turns_even_without_concurrency
    ShopifyFixture.run do |run|
      (1..10).each { |number| run.admin.arrange(ALPHA, "OrderPayments", order(number), body(number)) }
      run.admin.arrange(BETA, "OrderPayments", order(1), body(1))
      queue(run, ALPHA, (1..10))
      queue(run, BETA, [1])
      run.json("bin/shopify-worker", "--drain", "--limit", "2")
      assert_equal [1, 1], [processed(run, ALPHA), processed(run, BETA)]
    end
  end

  def test_turns_go_round_every_shop_and_start_with_the_oldest_delivery
    ShopifyFixture.run do |run|
      run.configure(shops: SHOPS)
      # The last shop by name has the oldest delivery, so it goes first.
      [GAMMA, ALPHA, BETA].each do |shop|
        (1..3).each { |number| run.admin.arrange(shop, "OrderPayments", order(number), body(number)) }
        queue(run, shop, (1..3))
      end
      run.json("bin/shopify-worker", "--drain", "--limit", "1")
      assert_equal [0, 0, 1], SHOPS.map { |shop| processed(run, shop) }
      run.json("bin/shopify-worker", "--drain", "--limit", "6")
      assert_equal [2, 2, 3], SHOPS.map { |shop| processed(run, shop) }
    end
  end

  def test_sigterm_finishes_running_fetches_and_claims_nothing_new
    ShopifyFixture.run do |run|
      run.configure(worker_concurrency: 4, worker_shop_concurrency: 4)
      track(run, ALPHA, (1..12).to_a, delay: 0.4)
      queue(run, ALPHA, (1..12))
      stdin, stdout, stderr, waiter = run.spawn("bin/shopify-worker", "--watch")
      stdin.close
      deadline = Time.now + 8
      sleep 0.01 until run.admin.requests.size == 4 || Time.now > deadline
      Process.kill("TERM", waiter.pid)
      assert waiter.value.success?, stderr.read
      stderr.read
      assert_equal({ "processed" => 4, "retry" => 0, "parked" => 0, "status" => "stopped" }, JSON.parse(stdout.read))
      assert_equal 4, run.admin.requests.size
      assert_equal [[4, 0]], run.read("SELECT SUM(processed), COUNT(claimed_by) FROM inbox")
    end
  end

  def test_a_conflicting_payment_defers_only_its_own_delivery
    ShopifyFixture.run do |run|
      run.configure(worker_concurrency: 4, worker_shop_concurrency: 4)
      run.admin.arrange(ALPHA, "OrderPayments", order(1), body(1))
      queue(run, ALPHA, [1], prefix: "first")
      run.json("bin/shopify-worker", "--drain")
      # Order 2 now reports a new payment plus one that belongs to order 1.
      run.admin.arrange(ALPHA, "OrderPayments", order(2), body(2, [sale(2), sale(1)]))
      [3, 4].each { |number| run.admin.arrange(ALPHA, "OrderPayments", order(number), body(number)) }
      queue(run, ALPHA, [2, 3, 4])
      result = run.json("bin/shopify-worker", "--drain", success: false)
      assert_equal [2, 1], result.values_at("processed", "retry")
      ids = run.read("SELECT transaction_id FROM transactions ORDER BY transaction_id").flatten
      assert_equal %w[1 3 4], ids.map { |id| id.split("/").last }, "the rejected order left nothing behind"
      assert_equal [["w-2", 1]], run.read("SELECT webhook_id, attempts FROM inbox WHERE processed = 0")
    end
  end

  def test_a_worker_killed_mid_fetch_leaves_every_delivery_recoverable
    ShopifyFixture.run do |run|
      run.configure(worker_concurrency: 8, worker_shop_concurrency: 8)
      numbers = (1000...1030).to_a
      track(run, ALPHA, numbers, delay: 0.1)
      queue(run, ALPHA, numbers)
      stdin, stdout, stderr, waiter = run.spawn("bin/shopify-worker", "--drain")
      stdin.close
      deadline = Time.now + 8
      sleep 0.005 until processed(run, ALPHA).positive? || Time.now > deadline
      Process.kill("KILL", waiter.pid)
      waiter.value
      [stdout, stderr].each(&:read)
      done = processed(run, ALPHA)
      assert_operator done, :<, 30
      assert_equal [[done]], run.read("SELECT COUNT(*) FROM transactions")
      assert_operator run.read("SELECT COUNT(claimed_by) FROM inbox").first.first, :>, 0

      run.json("bin/shopify-worker", "--drain")
      assert_equal [[30, 0]], run.read("SELECT SUM(processed), COUNT(claimed_by) FROM inbox")
      assert_equal "30.00", run.summary.fetch("totals").first.fetch("net")
    end
  end

  def test_a_delivery_retried_by_an_operator_during_its_fetch_does_not_stay_claimed
    ShopifyFixture.run do |run|
      queue(run, ALPHA, [1])
      run.admin.arrange(ALPHA, "OrderPayments", order(1), { errors: [{ message: "gone" }] }, code: 404) do
        run.json("bin/shopify-deliveries", "retry", ALPHA, "w-1") if run.read("SELECT requeues FROM inbox") == [[0]]
        run.admin.arrange(ALPHA, "OrderPayments", order(1), body(1))
      end
      assert_equal 1, run.json("bin/shopify-worker", "--drain").fetch("processed")
      assert_equal [[1, nil, nil]], run.read("SELECT processed, claimed_by, claimed_until FROM inbox")
    end
  end

  def test_limit_counts_running_fetches_and_bad_settings_are_rejected
    ShopifyFixture.run do |run|
      run.configure(worker_concurrency: 8, worker_shop_concurrency: 8)
      track(run, ALPHA, (1..9).to_a, delay: 0)
      queue(run, ALPHA, (1..9))
      assert_equal({ "processed" => 5, "retry" => 0, "parked" => 0, "status" => "limit" },
                   run.json("bin/shopify-worker", "--drain", "--limit", "5"))
      assert_equal 5, run.admin.requests.size
      [{ worker_concurrency: 0 }, { worker_concurrency: 65 }, { worker_concurrency: 2, worker_shop_concurrency: 3 }].each do |bad|
        run.configure(**bad)
        _stdout, stderr, status = run.command("bin/shopify-worker", "--drain")
        assert_equal 1, status.exitstatus
        assert_match(/worker_(shop_)?concurrency must be/, stderr)
      end
    end
  end
end
