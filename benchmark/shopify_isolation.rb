#!/usr/bin/env ruby
# One shop's Admin API stops responding while another shop is healthy. STUCK
# deliveries for the unresponsive shop are queued first, then HEALTHY ones, and
# one `bin/shopify-worker --drain` runs. Reports how long the healthy shop
# waits. With "postgres", the same runs through bin/shopify-pg-worker in a
# scratch schema of SHOPIFY_LEDGER_POSTGRES_URL.
# Usage: ruby benchmark/shopify_isolation.rb [STUCK] [HEALTHY] [CONCURRENCY] [sqlite|postgres]
require_relative "../lib/event_consumer/bundle"
require_relative "../test/support/shopify_scenarios"

stuck = Integer(ARGV.fetch(0, "20"))
healthy = Integer(ARGV.fetch(1, "40"))
concurrency = Integer(ARGV.fetch(2, "16"))
backend = ARGV.fetch(3, "sqlite")
abort "backend must be sqlite or postgres" unless %w[sqlite postgres].include?(backend)
latency = 0.05
timeout = 1

pg = nil
if backend == "postgres"
  require_relative "../lib/shopify_ledger/postgres"
  base_url = ENV.fetch("SHOPIFY_LEDGER_POSTGRES_URL")
  schema = ShopifyLedger::Postgres.scratch_schema_name
  plain = ShopifyLedger::Postgres::Database.new(base_url)
  plain.execute("CREATE SCHEMA #{schema}")
  ENV["SHOPIFY_LEDGER_POSTGRES_URL"] = ShopifyLedger::Postgres.scratch_url(base_url, schema)
  at_exit do
    pg&.close
    plain.execute("DROP SCHEMA IF EXISTS #{schema} CASCADE")
    plain.close
  end
  require_relative "../test/support/shopify_postgres_port"
  pg = ShopifyLedger::Postgres::Database.new(ENV.fetch("SHOPIFY_LEDGER_POSTGRES_URL")).migrate
end

result = ShopifyFixture.run do |run|
  run.extend(ShopifyPostgresPort::Run).postgres = pg if pg
  run.configure(worker_concurrency: concurrency, api_read_timeout: timeout)
  arrange = lambda do |shop, number, delay|
    order = "gid://shopify/Order/#{number}"
    transaction = ShopifyFixture.transaction("gid://shopify/OrderTransaction/#{number}", "SALE", "1.00")
    run.admin.arrange(shop, "OrderPayments", order,
                      { data: { order: { id: order, transactions: [transaction],
                                         transactionsCount: { count: 1, precision: "EXACT" } } } }) { sleep delay }
  end
  run.with_endpoint do
    [[ShopifyFixture::ALPHA, stuck, timeout * 1.5], [ShopifyFixture::BETA, healthy, latency]].each do |shop, count, delay|
      1.upto(count) do |number|
        arrange.call(shop, number, delay)
        code = run.deliver("d#{number}", shop: shop, payload: { id: number, admin_graphql_api_id: "gid://shopify/Order/#{number}" })
        raise "webhook got HTTP #{code}" unless code == 200
      end
    end
  end
  start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  stdin, stdout, stderr, waiter = run.spawn("bin/shopify-worker", "--drain")
  stdin.close
  readers = [stdout, stderr].map { |stream| Thread.new { stream.read } }
  waits = {}
  until waits.size == 2 || !waiter.alive?
    done = run.read("SELECT COUNT(*) FROM inbox WHERE shop = ? AND processed = 1", [ShopifyFixture::BETA]).first.first
    elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start).round(2)
    waits[:first] ||= elapsed if done.positive?
    waits[:all] ||= elapsed if done == healthy
    sleep 0.01
  end
  Process.kill("TERM", waiter.pid) if waiter.alive?
  waiter.value
  readers.each(&:value)
  { backend: backend, stuck_deliveries: stuck, healthy_deliveries: healthy, worker_concurrency: concurrency, api_read_timeout_seconds: timeout,
    healthy_shop_first_seconds: waits[:first], healthy_shop_all_seconds: waits[:all] }
end
puts JSON.generate(result)
