#!/usr/bin/env ruby
# Times `bin/reconcile` over ORDERS orders, 50 to a page, against the local fake
# Admin API, which delays every reply by LATENCY_MS. Each CONCURRENCY in the
# comma-separated list is run as worker_concurrency on a new ledger. The drive
# flush stays on, as in production.
# Usage: ruby benchmark/shopify_reconcile.rb [ORDERS] [LATENCY_MS] [CONCURRENCY]
require_relative "../lib/event_consumer/bundle"
require_relative "../test/support/shopify_scenarios"

orders = Integer(ARGV.fetch(0, "200"))
latency = Integer(ARGV.fetch(1, "50")) / 1000.0
concurrencies = ARGV.fetch(2, "1,8,16").split(",").map { |count| Integer(count) }
ids = (1..orders).map { |number| "gid://shopify/Order/#{number}" }
pages = ids.each_slice(50).to_a

results = concurrencies.map do |concurrency|
  ShopifyFixture.run do |run|
    run.configure(worker_concurrency: concurrency)
    pages.each_with_index do |page, index|
      following = "page-#{index + 1}" if index + 1 < pages.size
      run.admin.arrange(ShopifyFixture::ALPHA, "ReconcileOrders", ("page-#{index}" if index.positive?),
                        { data: { orders: { nodes: page.map { |id| { id: id } },
                                            pageInfo: { hasNextPage: !following.nil?, endCursor: following } } } }) { sleep latency }
    end
    ids.each_with_index do |id, index|
      transaction = ShopifyFixture.transaction("gid://shopify/OrderTransaction/#{index + 1}", "SALE", "1.00")
      run.admin.arrange(ShopifyFixture::ALPHA, "OrderPayments", id,
                        { data: { order: { id: id, transactions: [transaction],
                                           transactionsCount: { count: 1, precision: "EXACT" } } } }) { sleep latency }
    end
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    run.json("bin/reconcile", ShopifyFixture::ALPHA)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    { concurrency: concurrency, seconds: elapsed.round(2), orders_per_second: (orders / elapsed).round(1),
      transactions: run.read("SELECT COUNT(*) FROM transactions").first.first }
  end
end
puts JSON.pretty_generate(orders: orders, pages: pages.size, admin_latency_ms: (latency * 1000).round, runs: results)
