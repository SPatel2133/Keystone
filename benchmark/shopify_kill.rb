#!/usr/bin/env ruby
# SIGKILLs the webhook server at a random moment while concurrent senders post
# signed deliveries, ROUNDS times on one database. After every kill, each
# delivery that got HTTP 200 must already be stored. Senders then resend what
# was not acknowledged, as Shopify does, and at the end every delivery must be
# stored once and paid once. Usage:
#   ruby benchmark/shopify_kill.rb [ROUNDS] [SENDERS] [SEED]
require_relative "../lib/event_consumer/bundle"
require_relative "../test/support/shopify_scenarios"

rounds = Integer(ARGV.fetch(0, "50"))
senders = Integer(ARGV.fetch(1, "32"))
random = Random.new(Integer(ARGV.fetch(2, "1")))

ORDERS = 50 # Deliveries share these orders, so one Admin fetch completes many.
LOST = [EOFError, SystemCallError, Net::OpenTimeout, Net::ReadTimeout, IOError].freeze

def post(run, id, number, connection = nil)
  payload = { id: number, admin_graphql_api_id: "gid://shopify/Order/#{number}" }
  run.deliver(id, payload: payload, connection: connection)
end

result = ShopifyFixture.run do |run|
  ORDERS.times do |index|
    number = 1000 + index
    run.admin.order([ShopifyFixture.transaction("gid://shopify/OrderTransaction/#{number}", "SALE", "1.00")],
                    id: "gid://shopify/Order/#{number}")
  end
  acknowledged = {}
  sent = {}
  interrupted = 0
  stored_unacknowledged = 0
  missing = []
  rounds.times do |round|
    delay = random.rand(0.1..0.4)
    lost = Queue.new
    acks = Queue.new
    attempts = Queue.new
    run.with_endpoint do |waiter|
      threads = Array.new(senders) do |sender|
        Thread.new do
          connection = run.connection
          (0..).each do |index|
            id = "k#{round}-#{sender}-#{index}"
            number = 1000 + ((sender + index) % ORDERS)
            attempts << [id, number]
            code = post(run, id, number, connection)
            code == 200 ? acks << id : lost << id
          rescue *LOST
            lost << id
            break
          end
        end
      end
      sleep delay
      Process.kill("KILL", waiter.pid)
      threads.each(&:join)
    end
    attempts.size.times { id, number = attempts.pop; sent[id] = number }
    acks.size.times { acknowledged[acks.pop] = true }
    stored = run.read("SELECT webhook_id FROM inbox").flatten.to_h { |id| [id, true] }
    missing.concat(acknowledged.keys.reject { |id| stored[id] })
    retries = Array.new(lost.size) { lost.pop }
    interrupted += retries.size
    stored_unacknowledged += retries.count { |id| stored[id] }
    run.with_endpoint do
      connection = run.connection
      retries.each do |id|
        code = post(run, id, sent.fetch(id), connection)
        raise "resend of #{id} got HTTP #{code}" unless code == 200
      end
    end
  end
  run.json("bin/shopify-worker", "--drain")
  stored = run.read("SELECT webhook_id, COUNT(*) FROM inbox GROUP BY webhook_id")
  used = sent.values.uniq.size
  net = run.summary.fetch("totals").first.fetch("net")
  report = {
    rounds: rounds, senders: senders, deliveries: sent.size, acknowledged_before_kill: acknowledged.size,
    interrupted_requests: interrupted, stored_but_unacknowledged: stored_unacknowledged,
    acknowledged_but_missing: missing.uniq.size,
    stored: stored.size, stored_twice: stored.count { |_, count| count > 1 },
    unprocessed: run.read("SELECT COUNT(*) FROM inbox WHERE processed = 0").first.first,
    transactions: run.read("SELECT COUNT(*) FROM transactions").first.first,
    expected_net: format("%.2f", used), net: net
  }
  ok = missing.empty? && stored.size == sent.size && report[:stored_twice].zero? && report[:unprocessed].zero? &&
       report[:transactions] == used && net == report[:expected_net]
  report.merge(passed: ok)
end
puts JSON.pretty_generate(result)
exit 1 unless result.fetch(:passed)
