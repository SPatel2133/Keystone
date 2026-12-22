#!/usr/bin/env ruby
# Measures claiming a delivery and bin/shopify-status against a disposable inbox
# with a large parked and processed history, then claiming with many shops
# waiting. Usage: ruby benchmark/shopify_operations.rb [ROWS]
require_relative "../lib/event_consumer/bundle"
require_relative "../lib/shopify_ledger/config"
require_relative "../lib/shopify_ledger/storage"
require_relative "../lib/shopify_ledger/status"
require_relative "../lib/shopify_ledger/worker"
require "json"
require "tmpdir"

rows = Integer(ARGV.fetch(0, "50000"))
SHOP = "bench.myshopify.com".freeze
SELECT = "SELECT id FROM inbox %s WHERE processed = 0 AND parked_at IS NULL AND next_attempt_at <= ? ORDER BY id LIMIT 1".freeze

def mean_ms(repeats)
  start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  repeats.times { yield }
  ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) / repeats * 1000).round(3)
end

def config_for(path, shops)
  ShopifyLedger::Config.new({ "database" => path, "secret" => "x", "shops" => shops.to_h { |shop| [shop, { "token" => "t" }] } },
                            File.dirname(path))
end

# The worker's own claim, rolled back so every repeat sees the same rows.
def claim_ms(db, config)
  worker = ShopifyLedger::Worker.new(config)
  mean_ms(50) do
    db.execute("BEGIN IMMEDIATE")
    raise "nothing was claimed" unless worker.send(:claim, db, 1, []).size == 1

    db.execute("ROLLBACK")
  end
end

Dir.mktmpdir do |dir|
  path = File.join(dir, "bench.sqlite3")
  result = { rows_parked: rows, rows_processed: rows, rows_eligible: 1 }
  ShopifyLedger::Storage.new(path).connect do |db|
    db.transaction
    insert = "INSERT INTO inbox (shop, webhook_id, topic, order_id, attempts, processed, next_attempt_at, parked_at, received_at) " \
             "VALUES (?, ?, 'orders/updated', 'gid://shopify/Order/1', ?, ?, 1, ?, 1)"
    rows.times { |i| db.execute(insert, [SHOP, "parked-#{i}", 12, 0, 1]) }
    rows.times { |i| db.execute(insert, [SHOP, "done-#{i}", 1, 1, nil]) }
    db.execute(insert, [SHOP, "live", 0, 0, nil])
    db.commit
    now = Time.now.to_i
    { "worker_select" => "INDEXED BY inbox_eligible", "without_partial_index" => "INDEXED BY inbox_ready" }.each do |name, hint|
      sql = format(SELECT, hint)
      result[name] = {
        plan: db.execute("EXPLAIN QUERY PLAN #{sql}", [now]).map(&:last),
        mean_ms: mean_ms(50) { db.execute(sql, [now]) }
      }
    end
    result["claim_mean_ms"] = claim_ms(db, config_for(path, [SHOP]))
  end
  result["claim_mean_ms_by_shops_waiting"] = [1, 100, 1000, 5000].to_h do |count|
    shops = Array.new(count) { |index| format("shop-%05d.myshopify.com", index) }
    many = File.join(dir, "shops-#{count}.sqlite3")
    ShopifyLedger::Storage.new(many).connect do |db|
      db.transaction do
        shops.each { |shop| db.execute("INSERT INTO inbox (shop, webhook_id, topic, order_id, received_at) VALUES (?, 'w', 'orders/updated', 'o', 1)", [shop]) }
      end
      [count, claim_ms(db, config_for(many, shops))]
    end
  end
  config = config_for(path, [SHOP])
  result["status_report_mean_ms"] = mean_ms(5) { ShopifyLedger::Status.new(config).report([SHOP]) }
  puts JSON.pretty_generate(result)
end
