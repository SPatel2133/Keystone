#!/usr/bin/env ruby
# Stores DELIVERIES through the PostgreSQL webhook inbox from SENDERS threads,
# without HTTP, and reports throughput and latency. DELAY_MS adds that much in
# each direction between the inbox and the server, as a network would.
# Usage: ruby benchmark/postgres_intake.rb [DELIVERIES] [SENDERS] [DELAY_MS]
require "json"
require "socket"
require "uri"
require_relative "postgres_scratch"

deliveries = Integer(ARGV.fetch(0, "5000"))
senders = Integer(ARGV.fetch(1, "32"))
delay = Float(ARGV.fetch(2, "0")) / 1000

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

# Forwards one direction, holding each piece back for `delay` seconds. The
# driver waits for each reply, so there is never a second piece to overtake.
def forward(from, to, delay)
  Thread.new do
    loop do
      piece = from.readpartial(65_536)
      sleep delay
      to.write(piece)
    end
  rescue IOError, SystemCallError
    to.close
  end
end

def delayed(url, delay)
  target = URI.parse(url)
  listener = TCPServer.new("127.0.0.1", 0)
  Thread.new do
    loop do
      client = listener.accept
      server = TCPSocket.new(target.host, target.port)
      forward(client, server, delay)
      forward(server, client, delay)
    end
  end
  url.sub("#{target.host}:#{target.port}", "127.0.0.1:#{listener.addr[1]}")
end

db = postgres_scratch
url = ENV.fetch("SHOPIFY_LEDGER_POSTGRES_URL")
url = delayed(url, delay) if delay.positive?
inbox = ShopifyLedger::Postgres::Inbox.new(url)
work = Queue.new
deliveries.times { |index| work << index }
work.close
samples = Queue.new
start = now
Array.new(senders) do
  Thread.new do
    while (index = work.pop)
      began = now
      inbox.receive(shop: "alpha.myshopify.com", webhook_id: "w#{index}", topic: "orders/updated",
                    order_id: "gid://shopify/Order/#{index + 1}")
      samples << (now - began) * 1000
    end
  end
end.each(&:join)
elapsed = now - start
latencies = Array.new(samples.size) { samples.pop }.sort
puts JSON.generate(deliveries: deliveries, senders: senders, delay_ms_each_way: delay * 1000,
                   stored: db.get_first_value("SELECT COUNT(*) FROM inbox"),
                   stored_per_second: (deliveries / elapsed).round(1),
                   p50_ms: latencies[latencies.size / 2].round(2), p95_ms: latencies[(latencies.size * 0.95).floor].round(2),
                   max_ms: latencies.last.round(2))
