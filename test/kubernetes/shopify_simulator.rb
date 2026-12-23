#!/usr/bin/env ruby
# A small stand-in for Shopify, for the demo cluster. It makes up orders, sends
# Keystone a signed webhook for each change, and answers the Admin API over HTTPS
# as the shop's own domain. On purpose it loses some webhooks, repeats others and
# fails some API requests. A webhook that is not answered with 200 is sent again.
# It knows what every shop's totals should be, which Keystone is checked against.
require_relative "../../lib/event_consumer/bundle"
require "json"
require "net/http"
require "openssl"
require "securerandom"
require "time"
require "uri"
require "webrick"
require "webrick/https"

class ShopifySimulator
  API_PATH = "/admin/api/2026-10/graphql.json".freeze
  WINDOW = /updated_at:>='([^']+)' updated_at:<='([^']+)'/
  PAGE = 50
  SENDERS = 32
  # Shopify waits 5 s for an answer. It waits minutes before trying again, which
  # would only make the demo longer.
  ANSWER_WITHIN = 5
  RETRY_WAITS = [0.5, 1, 2, 4].freeze
  LOST = [SystemCallError, SocketError, IOError, Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout,
          Net::HTTPBadResponse].freeze

  # Amounts are whole cents, so the expected totals are exact.
  Order = Struct.new(:id, :shop, :sale, :refund, :updated_at)
  Webhook = Struct.new(:id, :shop, :topic, :body, :tries, :first_sent)

  def initialize(config, webhook_url)
    @secret = Array(config.fetch("secret")).first
    @tokens = config.fetch("shops").to_h { |shop, settings| [settings.fetch("token"), shop] }
    @url = URI(webhook_url)
    @lock = Mutex.new
    @orders = {}
    @by_shop = @tokens.values.to_h { |shop| [shop, []] }
    # Never reused, even by a simulator that replaces this one.
    @next_id = Time.now.to_i * 1000
    @ready = Thread::Queue.new
    @later = []
    @faults = 0.0
    reset
  end

  def run(tls:)
    SENDERS.times { Thread.new { loop { deliver(@ready.pop) } } }
    Thread.new { loop { release_due; sleep 0.02 } }
    api = WEBrick::HTTPServer.new(Port: 8443, BindAddress: "0.0.0.0", AccessLog: [], Logger: WEBrick::Log.new(File::NULL),
                                  MaxClients: 200, SSLEnable: true,
                                  SSLCertificate: OpenSSL::X509::Certificate.new(File.read(File.join(tls, "tls.crt"))),
                                  SSLPrivateKey: OpenSSL::PKey.read(File.read(File.join(tls, "tls.key"))))
    api.mount_proc(API_PATH) { |request, response| answer(request, response) }
    control = WEBrick::HTTPServer.new(Port: 8080, BindAddress: "0.0.0.0", AccessLog: [], Logger: WEBrick::Log.new(File::NULL))
    control.mount_proc("/healthz") { |_, response| response.body = "ok\n" }
    control.mount_proc("/orders") { |request, response| start(request.query); response.status = 202 }
    control.mount_proc("/report") { |_, response| response.body = JSON.generate(report) }
    control.mount_proc("/note") { |request, _| mark_dashboard(request.query.fetch("text")) }
    control.mount_proc("/confirmed") { |_, response| response.body = @lock.synchronize { @confirmed.keys }.join("\n") }
    %w[INT TERM].each { |signal| Signal.trap(signal) { exit!(0) } }
    Thread.new { api.start }
    puts "READY"
    control.start
  end

  private

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # Each batch of orders is counted from zero.
  def reset
    @counts = Hash.new(0)
    @attempts = Hash.new(0)
    @confirmed = {}
    @expected = Hash.new { |totals, shop| totals[shop] = Hash.new(0) }
    @creating = false
    @waiting = 0
    @last_confirmed = nil
    @longest_gap = 0.0
    @slowest = 0.0
  end

  def start(query)
    rate = Float(query.fetch("rate", "50"))
    seconds = Float(query.fetch("seconds", "30"))
    lose = Float(query.fetch("lose", "0.02"))
    repeat = Float(query.fetch("repeat", "0.03"))
    random = Random.new(Integer(query.fetch("seed", "1")))
    @lock.synchronize do
      raise WEBrick::HTTPStatus::Conflict, "still sending the last batch" if @creating || @waiting.positive?

      reset
      @faults = Float(query.fetch("faults", "0.02"))
      @creating = true
    end
    Thread.new { create((rate * seconds).round, rate, lose, repeat, random) }
  end

  def create(count, rate, lose, repeat, random)
    began = now
    count.times do |index|
      wait = began + (index / rate) - now
      sleep wait if wait.positive?
      order = place(@by_shop.keys[random.rand(@by_shop.size)], random.rand(500..25_000))
      notify("orders/updated", order, lose, repeat, random, 0)
      next unless random.rand < 0.2

      # The refund reaches the order now and its webhook a little later.
      refund(order, random.rand(100..order.sale))
      notify("refunds/create", order, lose, repeat, random, random.rand(0.2..3.0))
    end
  ensure
    @lock.synchronize { @creating = false }
  end

  def place(shop, cents)
    @lock.synchronize do
      order = Order.new(@next_id += 1, shop, cents, nil, Time.now.to_i)
      @orders["gid://shopify/Order/#{order.id}"] = order
      @by_shop[shop] << order
      @counts[:orders] += 1
      @expected[shop][:payments] += 1
      @expected[shop][:sales] += cents
      order
    end
  end

  def refund(order, cents)
    @lock.synchronize do
      order.refund = cents
      order.updated_at = Time.now.to_i
      @counts[:refunds] += 1
      @expected[order.shop][:payments] += 1
      @expected[order.shop][:refunds] += cents
    end
  end

  def notify(topic, order, lose, repeat, random, delay)
    if random.rand < lose
      @lock.synchronize { @counts[:lost_on_purpose] += 1 }
      return
    end
    payload = topic == "refunds/create" ? { id: order.id, order_id: order.id } : { id: order.id }
    webhook = Webhook.new(SecureRandom.uuid, order.shop, topic, JSON.generate(payload), 0, nil)
    copies = random.rand < repeat ? 2 : 1
    @lock.synchronize do
      @counts[:webhooks] += 1
      @counts[:repeated_on_purpose] += copies - 1
      @waiting += copies
      copies.times { |copy| @later << [now + delay + (copy * 0.5), webhook.dup] }
    end
  end

  def release_due
    due = @lock.synchronize do
      ready, @later = @later.partition { |at, _| at <= now }
      ready
    end
    due.each { |_, webhook| @ready << webhook }
  end

  def deliver(webhook)
    webhook.first_sent ||= now
    result = begin
      post(webhook)
    rescue *LOST => error
      error.class.name
    end
    @lock.synchronize do
      @attempts[result.to_s] += 1
      result == 200 ? confirm(webhook) : try_again(webhook)
    end
  end

  # A new connection each time, as from an outside sender, so each webhook can
  # reach a different server.
  def post(webhook)
    request = Net::HTTP::Post.new(@url.request_uri)
    request.body = webhook.body
    request["Content-Type"] = "application/json"
    request["Connection"] = "close"
    request["X-Shopify-Hmac-Sha256"] = [OpenSSL::HMAC.digest("SHA256", @secret, webhook.body)].pack("m0")
    request["X-Shopify-Shop-Domain"] = webhook.shop
    request["X-Shopify-Topic"] = webhook.topic
    request["X-Shopify-Webhook-Id"] = webhook.id
    Net::HTTP.start(@url.host, @url.port, open_timeout: 2, write_timeout: ANSWER_WITHIN, read_timeout: ANSWER_WITHIN,
                                          max_retries: 0) { |http| http.request(request).code.to_i }
  end

  def confirm(webhook)
    at = now
    @longest_gap = [@longest_gap, at - @last_confirmed].max if @last_confirmed
    @last_confirmed = at
    @slowest = [@slowest, at - webhook.first_sent].max
    @confirmed[webhook.id] = true
    @waiting -= 1
  end

  def try_again(webhook)
    @later << [now + RETRY_WAITS.fetch(webhook.tries, RETRY_WAITS.last), webhook]
    webhook.tries += 1
  end

  def report
    @lock.synchronize do
      expected = @expected.transform_values do |totals|
        { payments: totals[:payments], sales: totals[:sales], refunds: totals[:refunds], net: totals[:sales] - totals[:refunds] }
      end
      { creating: @creating, waiting: @waiting, confirmed: @confirmed.size, attempts: @attempts,
        longest_gap_seconds: @longest_gap.round(2), slowest_confirmation_seconds: @slowest.round(2),
        expected_cents: expected }.merge(@counts)
    end
  end

  # Marks this moment on the dashboard. The test goes on without one.
  def mark_dashboard(text)
    note = JSON.generate(dashboardUID: "keystone", tags: ["keystone-test"], text: text)
    Net::HTTP.post(URI("http://grafana/api/annotations"), note, "Content-Type" => "application/json")
  rescue *LOST
    nil
  end

  # The Admin API, slow and unreliable enough to matter.
  def answer(request, response)
    shop = @tokens[request["x-shopify-access-token"]]
    response["Content-Type"] = "application/json"
    return response.status = 401 unless shop && request["host"].to_s.split(":").first == shop

    sleep rand(0.04..0.08)
    if rand < @faults
      response.status = [429, 502, 503].sample
      response["Retry-After"] = "0.5" if response.status == 429
      return
    end
    query = JSON.parse(request.body)
    variables = query.fetch("variables")
    data = case query.fetch("operationName")
           when "OrderPayments" then { order: payments(shop, variables.fetch("id")) }
           when "ReconcileOrders" then { orders: updated_orders(shop, variables.fetch("filter"), variables["after"]) }
           end
    response.body = JSON.generate(data: data)
  end

  def payments(shop, id)
    order = @lock.synchronize { @orders[id]&.dup }
    return unless order && order.shop == shop

    sale = transaction((order.id * 10) + 1, "SALE", order.sale)
    transactions = [sale]
    transactions << transaction((order.id * 10) + 2, "REFUND", order.refund, parent: sale[:id]) if order.refund
    { id: id, transactions: transactions, transactionsCount: { count: transactions.size, precision: "EXACT" } }
  end

  def transaction(number, kind, cents, parent: nil)
    money = { amount: format("%d.%02d", *cents.divmod(100)), currencyCode: "CAD" }
    { id: "gid://shopify/OrderTransaction/#{number}", kind: kind, status: "SUCCESS",
      parentTransaction: parent && { id: parent }, amountSet: { shopMoney: money, presentmentMoney: money } }
  end

  # The cursor is the last order's place in the listing, so an order updated
  # between two pages cannot shift the rest.
  def updated_orders(shop, filter, after)
    from, to = WINDOW.match(filter).captures.map { |time| Time.iso8601(time).to_i }
    places = @lock.synchronize { @by_shop.fetch(shop).map { |order| [order.updated_at, order.id] } }
    places = places.select { |updated_at, _| updated_at.between?(from, to) }.sort
    places = places.drop_while { |place| (place <=> after.split(":").map(&:to_i)) <= 0 } if after
    page = places.first(PAGE)
    { nodes: page.map { |_, id| { id: "gid://shopify/Order/#{id}" } },
      pageInfo: { hasNextPage: places.size > PAGE, endCursor: page.last&.join(":") } }
  end
end

STDOUT.sync = true
config = JSON.parse(File.read(ENV.fetch("SHOPIFY_LEDGER_CONFIG")))
ShopifySimulator.new(config, ENV.fetch("WEBHOOK_URL")).run(tls: ENV.fetch("SHOPIFY_TLS"))
