require "json"
require "net/http"
require "openssl"
require "timeout"
require "uri"
require "zlib"
require_relative "config"
require_relative "log"
require_relative "strict_json"

module ShopifyLedger
  class Admin
    ORDER_ID = %r{\Agid://shopify/Order/[1-9][0-9]*\z}.freeze
    TRANSACTION_ID = %r{\Agid://shopify/OrderTransaction/[1-9][0-9]*\z}.freeze

    class Error < StandardError; end
    # Shopify answered, but this order's data cannot be used. Other orders can.
    class BadOrder < Error; end

    ORDER_PAYMENTS = <<~GRAPHQL.freeze
      query OrderPayments($id: ID!) {
        order(id: $id) {
          id
          transactionsCount { count precision }
          transactions {
            id
            kind
            status
            amountSet {
              shopMoney { amount currencyCode }
              presentmentMoney { amount currencyCode }
            }
            parentTransaction { id }
          }
        }
      }
    GRAPHQL

    RECONCILE_ORDERS = <<~GRAPHQL.freeze
      query ReconcileOrders($filter: String!, $after: String) {
        orders(first: 50, query: $filter, sortKey: UPDATED_AT, after: $after) {
          nodes { id }
          pageInfo { hasNextPage endCursor }
        }
      }
    GRAPHQL

    # Raised for failures that may succeed on an immediate retry: throttling,
    # gateway/server errors and connection failures. All queries are read-only,
    # so repeating one cannot change Shopify state.
    class Transient < Error
      attr_reader :retry_after

      def initialize(message, retry_after = nil)
        super(message)
        @retry_after = retry_after
      end
    end

    # Shopify failed with an internal error of its own. It is retried like any
    # outage, but one order can cause it every time while the shop is fine.
    class InternalError < Transient; end

    RETRY_STATUSES = [429, 500, 502, 503, 504].freeze
    BASE_DELAY = 0.25
    MAX_DELAY = 2.0
    OPEN_TIMEOUT = 5
    WRITE_TIMEOUT = 5
    # Far above a long order's transaction list, and checked after decompression.
    MAX_RESPONSE_BYTES = 8 * 1024 * 1024

    class ResponseTooLarge < StandardError; end
    private_constant :ResponseTooLarge

    # What using a connection raises when the other end has already closed it.
    CLOSED = [IOError, Errno::ECONNRESET, Errno::ECONNABORTED, Errno::EPIPE, OpenSSL::SSL::SSLError,
              Net::HTTPBadResponse].freeze
    private_constant :CLOSED

    # Opening a connection costs two round trips before a request can be sent,
    # so one whose reply was read to the end is kept for the next request. A
    # connection is out of the pool while a thread uses it, and the pool belongs
    # to the process, so it outlives the short-lived fetch threads.
    module Connections
      # As many as one worker can have fetches in flight.
      LIMIT = Config::MAX_WORKER_CONCURRENCY
      # Net::HTTP reconnects rather than send on one that has been idle longer.
      KEEP_ALIVE = 10

      @idle = {}
      @lock = Mutex.new

      class << self
        def take(endpoint) = @lock.synchronize { @idle[key(endpoint)]&.pop }

        def keep(endpoint, http)
          kept = @lock.synchronize do
            idle = (@idle[key(endpoint)] ||= [])
            idle.size < LIMIT && idle.push(http)
          end
          close(http) unless kept
        end

        def open(endpoint)
          http = Net::HTTP.new(endpoint.hostname, endpoint.port, nil)
          http.use_ssl = endpoint.scheme == "https"
          http.open_timeout = OPEN_TIMEOUT
          http.write_timeout = WRITE_TIMEOUT
          http.keep_alive_timeout = KEEP_ALIVE
          http
        end

        def close(http)
          http.finish if http.started?
        rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
          nil # Already broken.
        end

        private

        # A forked process must not write to its parent's sockets.
        def key(endpoint) = [Process.pid, endpoint.scheme, endpoint.hostname, endpoint.port]
      end
    end

    def self.delay(attempt, retry_after = nil)
      requested = retry_after || BASE_DELAY * (2**(attempt - 1))
      requested.clamp(0, MAX_DELAY)
    end

    def initialize(config, shop, sleeper: ->(seconds) { sleep(seconds) }, max_response_bytes: MAX_RESPONSE_BYTES)
      settings = config.api(shop)
      @shop = shop
      @endpoint = URI(settings.fetch("endpoint").to_s)
      @token = settings.fetch("token")
      @attempts = config.api_attempts
      @read_timeout = config.api_read_timeout
      @sleeper = sleeper
      @max_response_bytes = max_response_bytes
    end

    def order_transactions(order_id)
      data = request("OrderPayments", ORDER_PAYMENTS, id: order_id)
      order = data["order"]
      unless order.is_a?(Hash) && order["id"] == order_id
        raise BadOrder, "Admin API returned a missing or mismatched order"
      end

      transactions = order["transactions"]
      count = order["transactionsCount"]
      unless transactions.is_a?(Array) && count.is_a?(Hash) &&
             count["count"].is_a?(Integer) && count["count"] == transactions.length &&
             count["precision"] == "EXACT"
        raise BadOrder, "Admin API did not return a complete transaction list"
      end

      ids = transactions.map { |row| row["id"] if row.is_a?(Hash) }
      unless ids.all? { |id| id.is_a?(String) && id.match?(TRANSACTION_ID) } &&
             ids.uniq.length == ids.length
        raise BadOrder, "Admin API returned missing, invalid or repeated transaction IDs"
      end

      transactions
    end

    def orders_page(filter, after)
      data = request("ReconcileOrders", RECONCILE_ORDERS, filter: filter, after: after)
      orders = data["orders"]
      nodes = orders["nodes"] if orders.is_a?(Hash)
      page_info = orders["pageInfo"] if orders.is_a?(Hash)
      unless nodes.is_a?(Array) && page_info.is_a?(Hash) &&
             [true, false].include?(page_info["hasNextPage"]) &&
             page_info.key?("endCursor")
        raise Error, "Admin API returned malformed order pagination"
      end

      ids = nodes.map { |node| node["id"] if node.is_a?(Hash) }
      unless ids.all? { |id| id.is_a?(String) && id.match?(ORDER_ID) } && ids.uniq.length == ids.length
        raise Error, "Admin API returned missing, invalid or repeated order IDs"
      end

      more = page_info["hasNextPage"]
      cursor = page_info["endCursor"]
      if more && (ids.empty? || !cursor.is_a?(String) || cursor.empty?)
        raise Error, "Admin API omitted the next page cursor or returned an empty intermediate page"
      end

      [ids, more ? cursor : nil]
    end

    private

    def request(operation, query, variables)
      attempt = 0
      begin
        attempt += 1
        request_once(operation, query, variables)
      rescue Transient => error
        raise if attempt >= @attempts

        delay = self.class.delay(attempt, error.retry_after)
        Log.event("admin_api_retry", shop: @shop, operation: operation, attempt: attempt,
                                     delay_seconds: delay, error: error.message)
        @sleeper.call(delay)
        retry
      end
    end

    def request_once(operation, query, variables)
      post = Net::HTTP::Post.new(@endpoint.request_uri)
      post["Content-Type"] = "application/json"
      post["X-Shopify-Access-Token"] = @token
      post.body = JSON.generate(query: query, operationName: operation, variables: variables)
      response, raw = receive(post)

      unless response.is_a?(Net::HTTPSuccess)
        message = "Admin API returned HTTP #{response.code}"
        raise Error, message unless RETRY_STATUSES.include?(response.code.to_i)

        retry_after = Float(response["Retry-After"], exception: false)
        raise Transient.new(message, retry_after&.positive? ? retry_after : nil)
      end

      served_version = response["X-Shopify-API-Version"]
      if served_version && served_version != Config::API_VERSION
        raise Error, "Admin API did not serve the pinned version"
      end

      body = StrictJSON.parse(raw)
      codes = error_codes(body)
      raise Transient.new("Admin API throttled the query", bucket_wait(body)) if codes.include?("THROTTLED")
      raise InternalError, "Admin API reported an internal error" if codes.uniq == ["INTERNAL_SERVER_ERROR"]

      unless body.is_a?(Hash) && (!body.key?("errors") || body["errors"] == []) && body["data"].is_a?(Hash)
        raise Error, "Admin API returned GraphQL errors or missing data"
      end

      search = body.dig("extensions", "search") if body["extensions"].is_a?(Hash)
      if search.is_a?(Array) && search.any? { |entry| entry.is_a?(Hash) && entry["warnings"].is_a?(Array) && !entry["warnings"].empty? }
        raise Error, "Admin API reported search warnings"
      end

      pace(operation, body)
      body.fetch("data")
    rescue JSON::ParserError
      raise Error, "Admin API returned invalid JSON"
    rescue ResponseTooLarge
      raise Transient, "Admin API response exceeded #{@max_response_bytes} bytes"
    rescue IOError, SocketError, SystemCallError, Net::ProtocolError, Net::HTTPBadResponse,
           Net::HTTPHeaderSyntaxError, Timeout::Error, OpenSSL::SSL::SSLError, Zlib::Error => error
      raise Transient, "Admin API request failed (#{error.class})"
    end

    def error_codes(body)
      errors = body["errors"] if body.is_a?(Hash)
      return [] unless errors.is_a?(Array)

      errors.map { |error| error["extensions"]["code"] if error.is_a?(Hash) && error["extensions"].is_a?(Hash) }
    end

    # The socket timeouts limit each read, so a reply dripped a byte at a time
    # would never end. The whole request gets their sum, which is what a
    # worker's claim on a delivery assumes one request can take.
    def receive(post)
      Timeout.timeout(OPEN_TIMEOUT + WRITE_TIMEOUT + @read_timeout) do
        kept = Connections.take(@endpoint)
        (kept && exchange(kept, post, kept: true)) || exchange(Connections.open(@endpoint), post)
      end
    end

    # Sends on one connection and returns [response, body], keeping it only when
    # the reply succeeded and was read to its end. Returns nil if a kept
    # connection had been closed before any reply: that says nothing about this
    # request, and every query is read-only, so it is simply sent again.
    def exchange(http, post, kept: false)
      raw = String.new(encoding: Encoding::BINARY)
      replied = complete = false
      http.read_timeout = @read_timeout
      http.start unless http.started?
      response = http.request(post) do |reply|
        replied = true
        # Net::HTTP would otherwise pass off a reply cut short as a whole one.
        reply.ignore_eof = false
        reply.read_body do |chunk|
          raise ResponseTooLarge if raw.bytesize + chunk.bytesize > @max_response_bytes

          raw << chunk
        end
      end
      complete = response.is_a?(Net::HTTPSuccess)
      [response, raw]
    rescue *CLOSED
      raise unless kept && !replied

      nil
    ensure
      complete ? Connections.keep(@endpoint, http) : Connections.close(http)
    end

    # Shopify meters GraphQL by query cost from a leaky bucket and reports it in
    # extensions.cost. Waiting for the bucket to refill before the next call is
    # cheaper than being throttled and retrying.
    def pace(operation, body)
      wait = bucket_wait(body)
      return unless wait

      Log.event("admin_api_pacing", shop: @shop, operation: operation, wait_seconds: wait)
      @sleeper.call(wait)
    end

    def bucket_wait(body)
      cost = body.dig("extensions", "cost") if body["extensions"].is_a?(Hash)
      return unless cost.is_a?(Hash) && cost["throttleStatus"].is_a?(Hash)

      requested = cost["requestedQueryCost"]
      available, rate = cost["throttleStatus"].values_at("currentlyAvailable", "restoreRate")
      return unless [requested, available, rate].all? { |value| value.is_a?(Numeric) && value >= 0 } && rate.positive?

      deficit = requested - available
      deficit.positive? ? [(deficit / rate.to_f).round(3), MAX_DELAY].min : nil
    end
  end
end
