require "minitest/autorun"
require "minitest/mock"
require "open3"
require "socket"
require "timeout"
require_relative "../../lib/event_consumer/bundle"
require_relative "../../lib/shopify_ledger/reconciliation"
require_relative "../support/shopify_fixture"
require_relative "../support/shopify_fuzz"

# Runs when SHOPIFY_LEDGER_POSTGRES_URL points at a disposable database (CI uses
# a service container). Every test drops and recreates the ledger tables.
class ShopifyPostgresTest < Minitest::Test
  include ShopifyFixture

  URL = ENV["SHOPIFY_LEDGER_POSTGRES_URL"]
  ENV["PGAPPNAME"] ||= "keystone-test-#{Process.pid}"

  def setup
    skip "set SHOPIFY_LEDGER_POSTGRES_URL to run the PostgreSQL tests" unless URL
    require_relative "../../lib/shopify_ledger/postgres"
    @db = ShopifyLedger::Postgres::Database.new(URL)
    @db.execute("DROP TABLE IF EXISTS #{ShopifyLedger::Postgres::TABLES.join(', ')}")
    @db.migrate
  end

  def teardown
    @db&.close
  end

  # Drops this test's connections from the server's side, and those of the
  # processes it started, which inherit the name. Other test files run at the
  # same time on the same database.
  def cut_connections
    @db.execute("SELECT pg_terminate_backend(pid) FROM pg_stat_activity " \
                "WHERE application_name = current_setting('application_name') AND pid <> pg_backend_pid()")
  end

  def order_gid(number) = "gid://shopify/Order/#{number}"

  def arrange_order(run, number, amount, latency: 0)
    body = { data: { order: { id: order_gid(number),
                              transactions: [ShopifyFixture.transaction("gid://shopify/OrderTransaction/#{number}", "SALE", amount)],
                              transactionsCount: { count: 1, precision: "EXACT" } } } }
    run.admin.arrange(ALPHA, "OrderPayments", order_gid(number), body) { sleep latency }
  end

  def receive(webhook_id, number)
    ShopifyLedger::Postgres.receive(@db, shop: ALPHA, webhook_id: webhook_id, topic: "orders/updated", order_id: order_gid(number))
  end

  def worker(run, *arguments, seam: nil)
    relative = seam ? "test/support/shopify-pg-worker-with-hooks" : "bin/shopify-pg-worker"
    run.command(relative, *arguments, seam: seam)
  end

  def net(run)
    stdout, stderr, status = worker(run, "summary", ALPHA)
    assert status.success?, stderr
    JSON.parse(stdout).fetch("totals").fetch(0).fetch("net")
  end

  def config_for(run)
    ShopifyLedger::Config.read(run.instance_variable_get(:@config_path))
  end

  def in_process(run)
    saved = ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"]
    ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] = "1"
    yield config_for(run)
  ensure
    saved ? ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] = saved : ENV.delete("SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK")
  end

  def database_time
    @db.get_first_value("SELECT floor(extract(epoch from clock_timestamp()))::bigint")
  end

  # Runs the block while the fake Admin API is answering the order's fetch.
  def during_fetch(run, number, amount = "10.00", code: 200, &block)
    body = if code == 200
             { data: { order: { id: order_gid(number),
                                transactions: [ShopifyFixture.transaction("gid://shopify/OrderTransaction/#{number}", "SALE", amount)],
                                transactionsCount: { count: 1, precision: "EXACT" } } } }
           else
             { errors: [{ message: "down" }] }
           end
    run.admin.arrange(ALPHA, "OrderPayments", order_gid(number), body, code: code, &block)
  end

  def test_a_claim_outlasts_the_longest_possible_fetch
    ShopifyFixture.run do |run|
      run.configure(api_attempts: 3)
      receive("sale", 1)
      remaining = nil
      during_fetch(run, 1) { remaining = @db.get_first_value("SELECT claimed_until FROM inbox") - database_time }
      stdout, = worker(run, "--once")
      assert_equal({ "status" => "processed" }, JSON.parse(stdout))
      # Three requests of 5 s to open, 5 s to write, 10 s to read and a 2 s delay.
      assert_operator remaining, :>=, 66
    end
  end

  def test_a_failure_after_another_worker_took_over_the_claim_is_dropped
    ShopifyFixture.run do |run|
      run.configure(max_attempts: 1)
      receive("sale", 1)
      during_fetch(run, 1, code: 500) do
        @db.execute("UPDATE inbox SET claimed_by = 'other-machine', claimed_until = ?", [database_time + 60])
      end
      stdout, stderr, status = worker(run, "--once")
      assert status.success?, stderr
      assert_equal({ "status" => "idle" }, JSON.parse(stdout))
      assert_equal [[0, nil, "other-machine"]], @db.execute("SELECT attempts, parked_at, claimed_by FROM inbox")
    end
  end

  def test_a_lease_that_expires_during_a_fetch_loses_no_payment
    ShopifyFixture.run do |run|
      run.configure(max_attempts: 1)
      receive("sale", 1)
      in_process(run) do |config|
        first_request = true
        other = ShopifyLedger::Postgres::Database.new(URL)
        competing = nil
        during_fetch(run, 1) do
          next unless first_request

          first_request = false
          @db.execute("UPDATE inbox SET claimed_until = 0")
          competing = ShopifyLedger::Postgres::Worker.new(config, other, owner: "late").run_once
        end
        assert_equal "idle", ShopifyLedger::Postgres::Worker.new(config, @db, owner: "early").run_once
        assert_equal "processed", competing
        assert_equal [[1, nil, 0]], @db.execute("SELECT processed, parked_at, attempts FROM inbox")
        assert_equal [[1]], @db.execute("SELECT COUNT(*) FROM transactions")
      ensure
        other&.close
      end
    end
  end

  def test_a_fast_host_clock_does_not_take_over_a_live_lease
    ShopifyFixture.run do |run|
      receive("sale", 1)
      arrange_order(run, 1, "10.00")
      @db.execute("UPDATE inbox SET claimed_by = 'other-machine', claimed_until = ?", [database_time + 120])
      in_process(run) do |config|
        ahead = Time.now + 3600
        Time.stub(:now, ahead) do
          assert_equal "idle", ShopifyLedger::Postgres::Worker.new(config, @db).run_once
        end
      end
    end
  end

  def test_two_processes_with_the_same_machine_name_hold_separate_claims
    ShopifyFixture.run do |run|
      receive("sale", 1)
      owners = []
      during_fetch(run, 1, code: 500) do
        owners << @db.get_first_value("SELECT claimed_by FROM inbox")
      end
      in_process(run) do |config|
        2.times do
          ShopifyLedger::Postgres::Worker.new(config, @db, owner: "machine").run_once
          @db.execute("UPDATE inbox SET next_attempt_at = 0")
        end
      end
      assert_equal 2, owners.uniq.size, owners.inspect
      owners.each { |owner| assert owner.start_with?("machine:"), owner }
    end
  end

  def connect_with(setting)
    separator = URL.include?("?") ? "&" : "?"
    ShopifyLedger::Postgres::Database.new("#{URL}#{separator}options=-c#{setting.sub("=", "%3D")}")
  end

  def test_a_server_that_does_not_force_commits_to_disk_is_overruled_but_a_stricter_one_is_kept
    { "off" => "on", "local" => "on", "remote_apply" => "remote_apply" }.each do |server, expected|
      db = connect_with("synchronous_commit=#{server}")
      assert_equal expected, db.get_first_value("SHOW synchronous_commit"), server
      db.reset
      assert_equal expected, db.get_first_value("SHOW synchronous_commit"), "#{server} after reconnecting"
    ensure
      db&.close
    end
  end

  def test_connecting_to_a_server_that_never_answers_gives_up
    silent = TCPServer.new("127.0.0.1", 0)
    attempt = Thread.new do
      ShopifyLedger::Postgres::Database.new("postgres://postgres@127.0.0.1:#{silent.addr[1]}/ledger")
    rescue PG::Error => error
      error
    end
    assert attempt.join(30), "the connection attempt never gave up"
    assert_kind_of PG::ConnectionBad, attempt.value
  ensure
    attempt&.kill
    silent&.close
  end

  def test_webhooks_get_503_instead_of_hanging_while_the_inbox_is_locked
    ShopifyFixture.run do |run|
      ENV["SHOPIFY_LEDGER_INBOX"] = "postgres"
      run.with_endpoint do
        assert_equal 200, run.deliver("before")
        @db.transaction do |db|
          db.execute("LOCK TABLE inbox IN ACCESS EXCLUSIVE MODE")
          assert_equal 503, run.deliver("during")
        end
        assert_equal 200, run.deliver("during")
      end
      assert_equal [["before"], ["during"]], @db.execute("SELECT webhook_id FROM inbox ORDER BY id")
    ensure
      ENV.delete("SHOPIFY_LEDGER_INBOX")
    end
  end

  # Makes the database itself refuse to record a payment of this amount.
  def reject_amount(amount, sqlstate:, only_once: false)
    @db.execute("DROP SEQUENCE IF EXISTS rejections")
    @db.execute("CREATE SEQUENCE rejections")
    condition = only_once ? "nextval('rejections') = 1" : "true"
    @db.execute(<<~SQL)
      CREATE OR REPLACE FUNCTION reject_payment() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF NEW.amount = '#{amount}' AND #{condition} THEN
          RAISE EXCEPTION 'payment rejected' USING ERRCODE = '#{sqlstate}';
        END IF;
        RETURN NEW;
      END $$
    SQL
    @db.execute("CREATE TRIGGER reject_payment BEFORE INSERT ON transactions FOR EACH ROW EXECUTE FUNCTION reject_payment()")
  end

  def drain(run)
    stdout, stderr, status = worker(run, "--drain")
    [JSON.parse(stdout), status.exitstatus, stderr]
  end

  def inbox_rows(columns) = @db.execute("SELECT #{columns} FROM inbox ORDER BY id")

  def test_a_delivery_the_database_rejects_does_not_stop_the_others_and_parks
    ShopifyFixture.run do |run|
      run.configure(max_attempts: 2)
      { 1 => "13.00", 2 => "20.00", 3 => "30.00" }.each do |number, amount|
        arrange_order(run, number, amount)
        receive("d#{number}", number)
      end
      reject_amount("13.00", sqlstate: "23514")
      counts, status, = drain(run)
      assert_equal [2, 1, 0, 1], [*counts.values_at("processed", "retry", "parked"), status]
      assert_equal "50.00", net(run)
      @db.execute("UPDATE inbox SET next_attempt_at = 0")
      counts, = drain(run)
      assert_equal 1, counts.fetch("parked")
      assert_equal [[0, 2], [1, 0], [1, 0]], inbox_rows("processed, attempts")
    end
  end

  def test_data_postgres_cannot_store_defers_only_its_own_delivery
    ShopifyFixture.run do |run|
      run.admin.arrange(ALPHA, "OrderPayments", order_gid(1),
                        { data: { order: { id: order_gid(1), transactionsCount: { count: 1, precision: "EXACT" },
                                           transactions: [ShopifyFixture.transaction("gid://shopify/OrderTransaction/1", "SALE", "1.00",
                                                                                     parent: "bad\u0000parent")] } } })
      arrange_order(run, 2, "20.00")
      receive("nul", 1)
      receive("good", 2)
      counts, _status, stderr = drain(run)
      assert_equal [1, 1], counts.values_at("processed", "retry"), stderr
      assert_equal [[0, 1], [1, 0]], inbox_rows("processed, attempts")
    end
  end

  def test_a_deadlock_is_retried_without_using_an_attempt
    ShopifyFixture.run do |run|
      arrange_order(run, 1, "13.00")
      receive("sale", 1)
      reject_amount("13.00", sqlstate: "40P01", only_once: true)
      stdout, stderr, = worker(run, "--once")
      assert_equal({ "status" => "processed" }, JSON.parse(stdout), stderr)
      assert_equal [[1, 0]], inbox_rows("processed, attempts")
    end
  end

  def test_a_connection_lost_during_a_fetch_is_reopened_without_using_an_attempt
    ShopifyFixture.run do |run|
      run.configure(max_attempts: 1)
      receive("sale", 1)
      during_fetch(run, 1) do
        cut_connections
      end
      stdout, stderr, = worker(run, "--once")
      assert_equal({ "status" => "processed" }, JSON.parse(stdout), stderr)
      assert_equal [[1, 0, nil]], inbox_rows("processed, attempts, claimed_by")
      assert_equal 1, run.admin.requests.size
    end
  end

  def test_a_failing_database_backs_a_delivery_off_without_using_an_attempt
    ShopifyFixture.run do |run|
      run.configure(max_attempts: 1)
      arrange_order(run, 1, "13.00")
      receive("sale", 1)
      reject_amount("13.00", sqlstate: "53100") # disk full
      counts, status, = drain(run)
      assert_equal [1, 0, 1], [*counts.values_at("retry", "parked"), status]
      assert_equal [[0, 0, nil, nil]], inbox_rows("processed, attempts, parked_at, claimed_by")
      assert_operator inbox_rows("next_attempt_at").first.first, :>, database_time - 5
      assert_match(/payment rejected/, inbox_rows("last_error").first.first)
    end
  end

  def test_a_drain_stops_when_the_database_keeps_failing
    ShopifyFixture.run do |run|
      1.upto(8) do |number|
        arrange_order(run, number, "13.00")
        receive("d#{number}", number)
      end
      reject_amount("13.00", sqlstate: "53100")
      counts, status, = drain(run)
      assert_equal ["storage_error", 5, 1], [counts.fetch("status"), counts.fetch("retry"), status]
      assert_equal 5, run.admin.requests.size
    end
  end

  def test_an_unreachable_database_is_reported_without_a_backtrace
    ShopifyFixture.run do |run|
      _stdout, stderr, status = Open3.capture3(
        run.instance_variable_get(:@environment).merge("SHOPIFY_LEDGER_POSTGRES_URL" => "postgres://postgres@127.0.0.1:1/ledger"),
        File.join(ShopifyFixture::ROOT, "bin/shopify-pg-worker"), "--drain"
      )
      assert_equal 1, status.exitstatus, stderr
      assert_match(/\Ashopify ledger: PG::ConnectionBad/, stderr)
    end
  end

  # What PostgreSQL made of the block, run on its own connection while this
  # test's connection holds the lock that pg_dump or a long report would.
  def while_the_inbox_is_being_read
    @db.transaction do |db|
      db.execute("SELECT COUNT(*) FROM inbox")
      attempt = Thread.new do
        other = ShopifyLedger::Postgres::Database.new(URL)
        yield other
      rescue PG::Error => error
        error
      ensure
        other&.close
      end
      assert attempt.join(30), "the migration never gave up"
      attempt.value
    end
  end

  def schema_version = @db.get_first_value("SELECT MAX(version) FROM schema_migrations")

  def test_a_current_schema_is_not_locked_again_by_every_command
    result = while_the_inbox_is_being_read { |db| db.migrate && :migrated }
    assert_equal :migrated, result
  end

  def test_a_database_from_before_versioning_is_upgraded_with_its_rows
    receive("kept", 1)
    @db.execute("DROP TABLE IF EXISTS schema_migrations")
    @db.execute("ALTER TABLE inbox DROP COLUMN last_attempt_at, DROP COLUMN requeues")
    @db.migrate
    assert_equal [["kept", 0, nil]], @db.execute("SELECT webhook_id, requeues, last_attempt_at FROM inbox")
    assert_equal ShopifyLedger::Postgres::MIGRATIONS.size, schema_version
  end

  def test_an_upgrade_gives_up_on_a_busy_table_and_can_be_run_again
    @db.execute("DROP TABLE IF EXISTS schema_migrations")
    result = while_the_inbox_is_being_read(&:migrate)
    assert_kind_of PG::LockNotAvailable, result
    assert_nil @db.get_first_value("SELECT to_regclass('schema_migrations')::text")
    @db.migrate
    assert_equal ShopifyLedger::Postgres::MIGRATIONS.size, schema_version
  end

  def test_a_schema_from_a_newer_version_is_refused
    @db.execute("INSERT INTO schema_migrations (version, applied_at) VALUES (?, 0)", [ShopifyLedger::Postgres::MIGRATIONS.size + 1])
    error = assert_raises(ArgumentError) { @db.migrate }
    assert_match(/incompatible/, error.message)
  end

  # Without SQLite's write lock, the shop a round of turns started on can be
  # finished by another worker before the round comes back to it.
  def test_a_round_of_turns_ends_when_another_worker_finishes_a_shop_during_it
    ShopifyFixture.run do |run|
      [ALPHA, BETA].each do |shop|
        ShopifyLedger::Postgres.receive(@db, shop: shop, webhook_id: "w", topic: "orders/updated", order_id: order_gid(1))
      end
      in_process(run) do |config|
        claimer = ShopifyLedger::Postgres::Worker.new(config, @db)
        looked = []
        taken_elsewhere = lambda do |db, shop, *|
          looked << shop
          db.execute("UPDATE inbox SET processed = 1 WHERE shop = ?", [ALPHA])
          nil
        end
        claimer.stub(:take, taken_elsewhere) do
          assert_equal "idle", Timeout.timeout(20) { claimer.run_once }
        end
        assert_equal [ALPHA, BETA], looked
      end
    end
  end

  def test_an_interrupted_drain_hands_its_claims_back
    ShopifyFixture.run do |run|
      run.configure(worker_concurrency: 4, worker_shop_concurrency: 4)
      1.upto(4) do |number|
        arrange_order(run, number, "1.00", latency: 0.5)
        receive("d#{number}", number)
      end
      in_process(run) do |config|
        checks = 0
        interrupt = -> { (checks += 1) > 1 ? raise(Interrupt) : false }
        claimer = ShopifyLedger::Postgres::Worker.new(config, @db)
        arrange_order(run, 1, "1.00")
        assert_raises(Interrupt) { claimer.drain(stop: interrupt) }
      end
      assert_equal [[0]], @db.execute("SELECT COUNT(claimed_by) FROM inbox")
    end
  end

  def test_a_parallel_drain_stops_when_the_database_keeps_failing
    ShopifyFixture.run do |run|
      run.configure(worker_concurrency: 4, worker_shop_concurrency: 4)
      1.upto(30) do |number|
        arrange_order(run, number, "13.00")
        receive("d#{number}", number)
      end
      reject_amount("13.00", sqlstate: "53100")
      counts, status, = drain(run)
      assert_equal ["storage_error", 1], [counts.fetch("status"), status]
      # At most the five failures, and the fetches that were already running.
      assert_operator run.admin.requests.size, :<=, 12
      assert_equal [[0]], @db.execute("SELECT COUNT(claimed_by) FROM inbox")
    end
  end

  def test_an_operator_retry_frees_a_claim_left_by_a_worker_that_died
    ShopifyFixture.run do |run|
      arrange_order(run, 1, "10.00")
      receive("sale", 1)
      @db.execute("UPDATE inbox SET claimed_by = 'dead-machine', claimed_until = ?", [database_time + 3600])
      stdout, = worker(run, "--once")
      assert_equal({ "status" => "idle" }, JSON.parse(stdout))
      worker(run, "deliveries", "retry", ALPHA, "sale")
      stdout, = worker(run, "--once")
      assert_equal({ "status" => "processed" }, JSON.parse(stdout))
    end
  end

  def test_summary_of_a_shop_that_is_not_configured_is_an_error
    ShopifyFixture.run do |run|
      stdout, stderr, status = worker(run, "summary", "typo.myshopify.com")
      refute status.success?
      assert_empty stdout
      assert_match(/shop is not configured/, stderr)
    end
  end

  def test_an_order_the_database_cannot_record_is_parked_and_reconciliation_goes_on
    ShopifyFixture.run do |run|
      arrange_order(run, 1, "13.00")
      arrange_order(run, 2, "20.00")
      run.admin.page([order_gid(1), order_gid(2)])
      reject_amount("13.00", sqlstate: "23514")
      stdout, stderr, status = worker(run, "reconcile", ALPHA)
      assert status.success?, stderr
      assert_equal 1, JSON.parse(stdout).fetch("parked_orders")
      assert_equal "20.00", net(run)
      assert_equal [[order_gid(1)]], @db.execute("SELECT order_id FROM inbox WHERE parked_at IS NOT NULL")
    end
  end

  def test_an_orders_payments_are_found_through_an_index
    plan = @db.transaction do |db|
      db.execute("SET LOCAL enable_seqscan = off")
      db.execute("EXPLAIN SELECT amount FROM transactions WHERE shop = 'a' AND order_id = 'b'").flatten.join("\n")
    end
    assert_match(/transactions_by_shop_order/, plan)
  end

  def test_status_exports_prometheus_counts_for_postgres
    ShopifyFixture.run do |run|
      arrange_order(run, 1, "10.00")
      receive("sale", 1)
      worker(run, "--once")
      stdout, _stderr, status = worker(run, "status", "--prometheus", ALPHA)
      assert_equal 2, status.exitstatus
      assert_includes stdout.lines.map(&:chomp), %(shopify_ledger_deliveries{shop="#{ALPHA}",state="processed"} 1)
      refute_match(/10\.00/, stdout)
    end
  end

  def test_scratch_url_appends_search_path_with_or_without_existing_query
    assert_equal "postgres://user:pass@localhost/ledger?options=-csearch_path%3Dscratch",
                 ShopifyLedger::Postgres.scratch_url("postgres://user:pass@localhost/ledger", "scratch")
    assert_equal "postgres://user:pass@localhost/ledger?sslmode=require&options=-csearch_path%3Dscratch",
                 ShopifyLedger::Postgres.scratch_url("postgres://user:pass@localhost/ledger?sslmode=require", "scratch")
    assert_equal "host=db dbname=ledger options='-csearch_path=scratch'",
                 ShopifyLedger::Postgres.scratch_url("host=db dbname=ledger", "scratch")
  end

  def test_scratch_schema_names_include_process_and_random_suffix
    names = Array.new(2) { ShopifyLedger::Postgres.scratch_schema_name }

    assert_equal 2, names.uniq.size
    names.each { |name| assert_match(/\Ashopify_ledger_scratch_#{Process.pid}_[0-9a-f]{8}\z/, name) }
  end

  def test_postgres_fuzz_uses_a_scratch_schema_without_touching_public_rows
    @db.execute("CREATE TABLE public.keep_me (value TEXT PRIMARY KEY)")
    @db.execute("INSERT INTO public.keep_me VALUES ('keep')")
    @db.execute("INSERT INTO public.inbox (shop, webhook_id, topic, order_id, received_at) VALUES (?, ?, ?, ?, ?)",
                [ALPHA, "public-marker", "orders/updated", ORDER, Time.now.to_i])

    report = ShopifyFuzz.campaign(seed: 1000, runs: 1, steps: 1, backend: :postgres)
    assert_empty report["failures"], JSON.pretty_generate(report["failures"])
    assert_equal [["keep"]], @db.execute("SELECT value FROM public.keep_me")
    assert_equal [["public-marker"]], @db.execute("SELECT webhook_id FROM public.inbox WHERE shop = ? AND webhook_id = ?",
                                                  [ALPHA, "public-marker"])
  ensure
    @db&.execute("DELETE FROM public.inbox WHERE shop = ? AND webhook_id = ?", [ALPHA, "public-marker"])
    @db&.execute("DROP TABLE IF EXISTS public.keep_me")
  end

  def test_workers_on_four_machines_fetch_each_delivery_once_with_skip_locked
    ShopifyFixture.run do |run|
      1.upto(40) do |number|
        arrange_order(run, number, "#{number}.25", latency: 0.05)
        assert receive("delivery-#{number}", number)
      end
      refute receive("delivery-1", 1), "a redelivered webhook must not be inserted twice"
      workers = 1.upto(4).map do |machine|
        ENV["SHOPIFY_LEDGER_WORKER_ID"] = "machine-#{machine}"
        run.spawn("bin/shopify-pg-worker", "--drain")
      ensure
        ENV.delete("SHOPIFY_LEDGER_WORKER_ID")
      end
      counts = workers.map do |stdin, stdout, stderr, waiter|
        stdin.close
        output = stdout.read
        stderr.read
        assert waiter.value.success?
        JSON.parse(output).fetch("processed")
      end
      assert_equal 40, counts.sum
      assert_operator counts.count(&:positive?), :>, 1, "work should spread across machines: #{counts}"
      assert_equal 40, run.admin.requests.size
      assert_equal [[40, 0]], @db.execute("SELECT SUM(processed), COUNT(claimed_by) FROM inbox")
      assert_equal "830.00", net(run)
    end
  end

  def test_a_worker_killed_before_commit_keeps_its_lease_until_it_expires
    ShopifyFixture.run do |run|
      arrange_order(run, 1, "100.00")
      receive("sale", 1)
      _stdout, _stderr, status = worker(run, "--once", seam: "before_commit")
      assert_equal 9, status.termsig
      assert_equal [[0, 0]], [[@db.get_first_value("SELECT processed FROM inbox"), @db.get_first_value("SELECT COUNT(*) FROM transactions")]]
      assert_operator @db.get_first_value("SELECT claimed_until FROM inbox"), :>, Time.now.to_i

      stdout, = worker(run, "--once")
      assert_equal({ "status" => "idle" }, JSON.parse(stdout), "the dead worker's lease has not expired")
      @db.execute("UPDATE inbox SET claimed_until = 0")
      stdout, = worker(run, "--once")
      assert_equal({ "status" => "processed" }, JSON.parse(stdout))
      assert_equal "100.00", net(run)
    end
  end

  def test_a_worker_killed_after_commit_never_counts_a_payment_twice
    ShopifyFixture.run do |run|
      arrange_order(run, 1, "100.00")
      receive("sale", 1)
      _stdout, _stderr, status = worker(run, "--once", seam: "after_commit")
      assert_equal 9, status.termsig
      assert_equal [[1, nil]], @db.execute("SELECT processed, claimed_by FROM inbox")
      receive("sale-again", 1)
      stdout, = worker(run, "--once")
      assert_equal({ "status" => "processed" }, JSON.parse(stdout))
      assert_equal [[1]], @db.execute("SELECT COUNT(*) FROM transactions")
      assert_equal "100.00", net(run)
    end
  end

  def test_admin_failures_back_off_and_park
    ShopifyFixture.run do |run|
      run.configure(max_attempts: 2)
      run.admin.arrange(ALPHA, "OrderPayments", order_gid(1), { errors: [{ message: "down" }] }, code: 500)
      receive("sale", 1)
      stdout, = worker(run, "--once")
      assert_equal({ "status" => "retry" }, JSON.parse(stdout))
      stdout, = worker(run, "--once")
      assert_equal({ "status" => "idle" }, JSON.parse(stdout), "the retry waits for its backoff")
      @db.execute("UPDATE inbox SET next_attempt_at = 0")
      stdout, = worker(run, "--once")
      assert_equal({ "status" => "parked" }, JSON.parse(stdout))
      assert_equal [[0, 2, nil]], @db.execute("SELECT processed, attempts, claimed_by FROM inbox")
      refute_nil @db.get_first_value("SELECT parked_at FROM inbox")
    end
  end

  def test_parked_delivery_during_fetch_is_not_applied_on_postgres
    ShopifyFixture.run do |run|
      arrange_order(run, 1, "10.00")
      receive("sale", 1)
      run.admin.arrange(ALPHA, "OrderPayments", order_gid(1),
                        { data: { order: { id: order_gid(1),
                                           transactions: [ShopifyFixture.transaction("gid://shopify/OrderTransaction/1", "SALE", "10.00")],
                                           transactionsCount: { count: 1, precision: "EXACT" } } } }) do
        @db.execute("UPDATE inbox SET parked_at = ?, claimed_by = NULL, claimed_until = NULL WHERE webhook_id = ?",
                    [Time.now.to_i, "sale"])
      end

      stdout, stderr, status = worker(run, "--once")
      assert status.success?, stderr
      assert_equal({ "status" => "idle" }, JSON.parse(stdout))
      assert_equal [[0, 1]], @db.execute("SELECT processed, COUNT(*) FROM inbox GROUP BY processed")
      assert_equal [[0]], @db.execute("SELECT COUNT(*) FROM transactions")
    end
  end

  def test_concurrent_postgres_migrations_are_serialized
    @db.execute("DROP TABLE IF EXISTS #{ShopifyLedger::Postgres::TABLES.join(', ')}")
    ready = Queue.new
    start = Queue.new
    threads = Array.new(6) do
      Thread.new do
        db = ShopifyLedger::Postgres::Database.new(URL)
        begin
          ready << true
          start.pop
          db.migrate
          nil
        rescue StandardError => error
          error
        ensure
          db&.close
        end
      end
    end
    6.times { ready.pop }
    6.times { start << true }

    failures = threads.map(&:value).compact
    assert_empty failures.map { |error| "#{error.class}: #{error.message}" }
  end

  def test_fixed_fuzz_seeds_keep_every_invariant_on_postgres
    report = ShopifyFuzz.campaign(seed: 20_261_119, runs: 25, steps: 200, backend: :postgres)
    assert_empty report["failures"], JSON.pretty_generate(report["failures"])
    assert_operator report["operations"].fetch("crash_before_commit"), :>, 0
  end

  def test_fuzz_seeds_with_real_drains_on_several_machines_and_killed_workers
    report = ShopifyFuzz.campaign(seed: 7, runs: 3, steps: 60, processes: true, backend: :postgres)
    assert_empty report["failures"], JSON.pretty_generate(report["failures"])
    assert_operator report["operations"].fetch("kill_mid_fetch"), :>, 0
  end

  def test_webhooks_ingest_into_postgres_end_to_end
    ShopifyFixture.run do |run|
      arrange_order(run, 101, "100.00")
      ENV["SHOPIFY_LEDGER_INBOX"] = "postgres"
      run.with_endpoint do
        assert_equal 200, run.deliver("sale")
        assert_equal 200, run.deliver("sale"), "a redelivery is acknowledged once stored"
        assert_equal 409, run.deliver("sale", topic: "refunds/create"), "the same delivery ID cannot change identity"
        assert_equal 401, run.deliver("forged", signature: "bad")
      end
      assert_equal [[ALPHA, "sale", ORDER]], @db.execute("SELECT shop, webhook_id, order_id FROM inbox")
      refute File.exist?(run.database), "SQLite must not receive deliveries"
      stdout, = worker(run, "--once")
      assert_equal({ "status" => "processed" }, JSON.parse(stdout))
      assert_equal "100.00", net(run)
    ensure
      ENV.delete("SHOPIFY_LEDGER_INBOX")
    end
  end

  def test_reconciliation_repairs_missed_webhooks_and_resumes_on_postgres
    ShopifyFixture.run do |run|
      arrange_order(run, 1, "10.00")
      arrange_order(run, 2, "20.00")
      run.admin.page([order_gid(1)], next_cursor: "p1")
      run.admin.arrange(ALPHA, "ReconcileOrders", "p1", { errors: [{ message: "down" }] }, code: 500)
      _stdout, _stderr, status = worker(run, "reconcile", ALPHA)
      assert_equal 1, status.exitstatus
      assert_equal [["failed", 1, "p1"]], @db.execute("SELECT status, pages, cursor FROM reconciliation_runs")
      assert_equal "10.00", net(run)

      run.admin.page([order_gid(2)], after: "p1")
      stdout, stderr, status = worker(run, "reconcile", ALPHA)
      assert status.success?, stderr
      refute_nil JSON.parse(stdout).fetch("synced_through")
      assert_equal [["completed", 2]], @db.execute("SELECT status, pages FROM reconciliation_runs ORDER BY id LIMIT 1")
      assert_equal "30.00", net(run)
      # The retry resumed at the saved cursor; then a fresh window scanned from the start.
      pages = run.admin.requests.select { |request| request["operation"] == "ReconcileOrders" }.map { |request| request["variables"]["after"] }
      assert_equal [nil, "p1", "p1", nil, "p1"], pages
    end
  end

  def test_status_reports_postgres_deliveries_reconciliation_and_payments
    ShopifyFixture.run do |run|
      arrange_order(run, 1, "10.00")
      receive("sale", 1)
      run.admin.arrange(ALPHA, "OrderPayments", order_gid(2), { errors: [{ message: "down" }] }, code: 500)
      receive("broken", 2)
      drain_stdout, drain_stderr, drain_status = worker(run, "--drain")
      assert_equal 1, drain_status.exitstatus, drain_stderr
      assert_equal 1, JSON.parse(drain_stdout).fetch("retry")
      run.admin.page([order_gid(1)])
      stdout, = worker(run, "reconcile", ALPHA)
      refute_nil JSON.parse(stdout).fetch("synced_through")
      stdout, stderr, status = worker(run, "status", ALPHA)
      assert_equal 0, status.exitstatus, stderr
      shop = JSON.parse(stdout).fetch("shops").first
      assert_equal "ok", shop.fetch("health")
      assert_equal [1, 1, 1], shop.fetch("deliveries").values_at("processed", "pending", "failing")
      assert_equal({ "total" => 1, "from_webhooks" => 1, "repaired_by_reconciliation" => 0, "unknown_source" => 0 },
                   shop.fetch("transactions"))
      assert_equal "10.00", shop.fetch("totals").first.fetch("net")
      assert_equal 0, shop.fetch("payments").fetch("open_transactions")
    end
  end

  def test_operators_list_retry_and_audit_deliveries_on_postgres
    ShopifyFixture.run do |run|
      run.configure(max_attempts: 1)
      run.admin.arrange(ALPHA, "OrderPayments", order_gid(1), { errors: [{ message: "down" }] }, code: 500)
      receive("sale", 1)
      worker(run, "--once")
      stdout, = worker(run, "deliveries", "list", ALPHA, "parked")
      parked = JSON.parse(stdout).fetch("deliveries")
      assert_equal [["sale", "parked", 1]], parked.map { |row| row.values_at("webhook_id", "state", "attempts") }

      arrange_order(run, 1, "10.00")
      stdout, stderr, status = worker(run, "deliveries", "retry", ALPHA, "sale")
      assert status.success?, stderr
      assert_equal ["pending", 1], JSON.parse(stdout).values_at("state", "requeues")
      worker(run, "--once")
      _stdout, stderr, status = worker(run, "deliveries", "retry", ALPHA, "sale")
      assert_equal 1, status.exitstatus
      assert_match(/already processed/, stderr)

      stdout, stderr, status = worker(run, "audit", ALPHA, "--order", order_gid(1))
      assert status.success?, stderr
      audit = JSON.parse(stdout)
      assert_equal [["delivery", "sale"]], audit.fetch("transactions").map { |row| row.values_at("recorded_by", "reference") }
      assert_equal [["sale", "processed", 1]], audit.fetch("deliveries").map { |row| row.values_at("webhook_id", "state", "requeues") }
      assert_equal "10.00", audit.fetch("totals").first.fetch("net")
    end
  end

  # The server finds its connection gone only when it uses it. The webhook that
  # finds out is saved over a new one, not refused.
  def test_webhook_ingest_reconnects_after_the_database_drops_its_connection
    ShopifyFixture.run do |run|
      ENV["SHOPIFY_LEDGER_INBOX"] = "postgres"
      run.with_endpoint do
        assert_equal 200, run.deliver("before")
        cut_connections
        assert_equal 200, run.deliver("during")
        assert_equal 200, run.deliver("during"), "sent again, it is still stored once"
        assert_equal 200, run.deliver("after")
      end
      assert_equal [["before"], ["during"], ["after"]], @db.execute("SELECT webhook_id FROM inbox ORDER BY id")
    ensure
      ENV.delete("SHOPIFY_LEDGER_INBOX")
    end
  end

  # Found in review: two workers completing different deliveries of one order
  # insert the same payment; the second must see the first, not a unique violation.
  def test_concurrent_applies_of_the_same_order_do_not_collide
    entries = ShopifyLedger::Payments.entries(JSON.parse(JSON.generate([ShopifyFixture.transaction(SALE, "SALE", "100.00")])))
    other = ShopifyLedger::Postgres::Database.new(URL)
    @db.transaction do
      ShopifyLedger::Payments.apply(@db, ALPHA, ORDER, entries, source: "delivery:a")
      waiting = Thread.new { other.transaction { ShopifyLedger::Payments.apply(other, ALPHA, ORDER, entries, source: "delivery:b") } }
      sleep 0.3
      assert waiting.alive?, "the second apply waits for the first commit"
      @waiting = waiting
    end
    assert_equal 0, @waiting.value
    assert_equal [[1, "delivery:a"]], @db.execute("SELECT COUNT(*), MIN(source) FROM transactions")
  ensure
    other&.close
  end

  def test_completed_deliveries_record_their_last_attempt
    ShopifyFixture.run do |run|
      arrange_order(run, 1, "10.00")
      receive("sale", 1)
      worker(run, "--once")
      refute_nil @db.get_first_value("SELECT last_attempt_at FROM inbox")
    end
  end

  # Found by fuzzer: workers completing different deliveries of one order at
  # once locked inbox rows in different orders and could deadlock.
  def test_concurrent_workers_on_the_same_orders_never_deadlock
    ShopifyFixture.run do |run|
      ENV["SHOPIFY_LEDGER_CONFIG"] = File.join(File.dirname(run.database), "config.json")
      ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] = "1"
      config = ShopifyLedger::Config.load
      1.upto(20) do |number|
        arrange_order(run, number, "1.00", latency: 0.01)
        3.times { |update| receive("d-#{number}-#{update}", number) }
      end
      connections = Array.new(4) { ShopifyLedger::Postgres::Database.new(URL) }
      threads = connections.each_with_index.map do |db, index|
        Thread.new { ShopifyLedger::Postgres::Worker.new(config, db, owner: "t#{index}").drain }
      end
      Timeout.timeout(60) { threads.each(&:value) }
      assert_equal [[60]], @db.execute("SELECT SUM(processed) FROM inbox")
      assert_equal "20.00", ShopifyLedger::Payments.summary(@db, ALPHA).first.fetch("net")
    ensure
      connections&.each(&:close)
      ENV.delete("SHOPIFY_LEDGER_CONFIG")
      ENV.delete("SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK")
    end
  end

  # Found in review: the PostgreSQL worker lacked SQLite's attempts guard, so a
  # failure that began before an operator retry parked the requeued delivery.
  def test_operator_retry_during_a_failing_fetch_is_not_overwritten_on_postgres
    ShopifyFixture.run do |run|
      run.configure(max_attempts: 1)
      down = { errors: [{ message: "down" }] }
      receive("sale", 1)
      retried = false
      run.admin.arrange(ALPHA, "OrderPayments", order_gid(1), down, code: 500) do
        unless retried
          retried = true
          worker(run, "deliveries", "retry", ALPHA, "sale")
          arrange_order(run, 1, "10.00")
        end
      end
      stdout, stderr, status = worker(run, "--once")
      assert_equal 0, status.exitstatus, stderr
      assert_equal({ "status" => "processed" }, JSON.parse(stdout))
      assert_equal [[1, nil, 0, 1]], @db.execute("SELECT processed, parked_at, attempts, requeues FROM inbox")
    end
  end

  def test_concurrent_first_reconciliation_run_retries_a_competing_insert
    previous_http_setting = ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"]
    ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] = "1"
    ShopifyFixture.run do |run|
      run.admin.page([])
      config_path = run.instance_variable_get(:@config_path)
      config = ShopifyLedger::Config.new(JSON.parse(File.read(config_path)), File.dirname(config_path))
      now = Time.now.utc
      clock = -> { now }
      window_start = (now - 7 * 24 * 60 * 60).iso8601
      window_end = (now + 60).iso8601
      other = ShopifyLedger::Postgres::Database.new(URL)
      reconciliation = ShopifyLedger::Reconciliation.new(config, clock: clock, store: ShopifyLedger::Postgres::Store.new(@db))
      read_checkpoint = reconciliation.method(:read_checkpoint)
      inserted = false
      reconciliation.stub(:read_checkpoint, lambda { |db, shop|
        checkpoint = read_checkpoint.call(db, shop)
        unless inserted
          inserted = true
          other.execute(<<~SQL, [ALPHA, window_start, window_end, now.to_i, now.to_i])
            INSERT INTO reconciliation_runs (shop, window_start, window_end, status, started_at, updated_at)
            VALUES (?, ?, ?, 'running', ?, ?)
          SQL
        end
        checkpoint
      }) do
        assert_equal window_end, reconciliation.run(ALPHA)
      end
      assert_equal [["completed", 1, nil]], @db.execute("SELECT status, pages, cursor FROM reconciliation_runs")
    ensure
      other&.close
    end
  ensure
    previous_http_setting ? ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] = previous_http_setting : ENV.delete("SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK")
  end
end
