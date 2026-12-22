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
