#!/usr/bin/env ruby
# Sends DELIVERIES signed webhooks from SENDERS concurrent threads while
# WORKERS processes write to the same ledger, and reports acknowledgment codes
# and latency. Usage:
#   ruby benchmark/shopify_ingest.rb [DELIVERIES] [SENDERS] [WORKERS] [BACKLOG] [CONCURRENCY] [sqlite|postgres]
# Without BACKLOG, each worker repeats `bin/shopify-worker --drain` and is idle
# whenever it has caught up. BACKLOG stores that many deliveries for other
# orders first and runs `--watch` workers, so they write for the whole run; the
# report then includes what they completed per second. CONCURRENCY is each
# worker's worker_concurrency. Workers fetch from the fake Admin API over HTTP.
# With "postgres", webhooks and `bin/shopify-pg-worker` use a scratch schema of
# SHOPIFY_LEDGER_POSTGRES_URL.
require_relative "../lib/event_consumer/bundle"
require_relative "../test/support/shopify_scenarios"
require_relative "../lib/shopify_ledger/storage"

deliveries = Integer(ARGV.fetch(0, "400"))
senders = Integer(ARGV.fetch(1, "8"))
workers = Integer(ARGV.fetch(2, "4"))
backlog = Integer(ARGV.fetch(3, "0"))
concurrency = Integer(ARGV.fetch(4, "1"))
backend = ARGV.fetch(5, "sqlite")
abort "backend must be sqlite or postgres" unless %w[sqlite postgres].include?(backend)
pg = nil
if backend == "postgres"
  require_relative "postgres_scratch"
  pg = postgres_scratch
end

def percentile(sorted, fraction) = sorted[[(sorted.size * fraction).ceil - 1, 0].max]

result = ShopifyFixture.run do |run|
  run.configure(worker_concurrency: concurrency, worker_shop_concurrency: concurrency)
  run.extend(ShopifyPostgresPort::Run).postgres = pg if pg
  (deliveries + backlog).times do |index|
    order = "gid://shopify/Order/#{1000 + index}"
    run.admin.order([ShopifyFixture.transaction("gid://shopify/OrderTransaction/#{1000 + index}", "SALE", "1.00")], id: order)
  end
  waiting = Array.new(backlog) do |index|
    [ShopifyFixture::ALPHA, "backlog-#{index}", "orders/updated", "gid://shopify/Order/#{1000 + deliveries + index}"]
  end
  if pg
    waiting.each_slice(1000) { |rows| ShopifyLedger::Postgres.receive_group(pg, rows) }
  else
    ShopifyLedger::Storage.new(run.database).connect do |db|
      ShopifyLedger::Storage.transaction(db) do
        waiting.each { |row| db.execute("INSERT INTO inbox (shop, webhook_id, topic, order_id, received_at) VALUES (?, ?, ?, ?, ?)", [*row, Time.now.to_i]) }
      end
    end
  end
  completed = -> { run.read("SELECT COALESCE(SUM(processed), 0) FROM inbox").first.first }
  run.with_endpoint do
    stop = false
    watchers = Array.new(backlog.positive? ? workers : 0) do
      stdin, stdout, stderr, waiter = run.spawn("bin/shopify-worker", "--watch")
      stdin.close
      # Read both, or a worker blocks on a full pipe.
      [waiter, Thread.new { stdout.read }, Thread.new { stderr.read }]
    end
    drains = Array.new(backlog.positive? ? 0 : workers) do
      Thread.new do
        outcomes = Hash.new(0)
        until stop
          _stdout, _stderr, status = run.command("bin/shopify-worker", "--drain")
          outcomes[status.exitstatus] += 1
        end
        outcomes
      end
    end
    sleep 1 if backlog.positive? # Until the workers have started.
    queue = Queue.new
    deliveries.times { |index| queue << index }
    queue.close
    samples = Queue.new
    completed_before = completed.call
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Array.new(senders) do
      Thread.new do
        while (index = queue.pop)
          number = 1000 + index
          payload = { id: number, admin_graphql_api_id: "gid://shopify/Order/#{number}" }
          loop do
            began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            code = run.deliver("ingest-#{number}", payload: payload)
            samples << [code, Process.clock_gettime(Process::CLOCK_MONOTONIC) - began]
            break if code == 200 # Shopify retries anything else; so does this sender.
          end
        end
      end
    end.each(&:join)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
    completed_during = completed.call - completed_before
    stop = true
    drains.each(&:join)
    watchers.each { |waiter, _, _| Process.kill("TERM", waiter.pid) }
    watchers.each { |waiter, stdout, stderr| waiter.value.success? or raise "worker failed: #{stdout.value}#{stderr.value[-2000..]}" }
    run.json("bin/shopify-worker", "--drain") unless backlog.positive?
    all = Array.new(samples.size) { samples.pop }
    latencies = all.select { |code, _| code == 200 }.map { |_, seconds| seconds * 1000 }.sort
    {
      backend: backend, deliveries: deliveries, senders: senders, drain_workers: workers,
      responses: all.group_by(&:first).transform_values(&:size),
      ack_per_second: (deliveries / elapsed).round(1),
      backlog: backlog, worker_concurrency: concurrency,
      worker_completed_per_second: (backlog.positive? ? (completed_during / elapsed).round(1) : nil),
      ack_p50_ms: percentile(latencies, 0.5).round(2), ack_p95_ms: percentile(latencies, 0.95).round(2),
      ack_max_ms: latencies.last.round(2),
      stored: run.read("SELECT COUNT(*), SUM(processed) FROM inbox").first,
      transactions: run.read("SELECT COUNT(*) FROM transactions").first.first,
      net: run.summary.fetch("totals").first&.fetch("net")
    }
  end
end
puts JSON.pretty_generate(result)
