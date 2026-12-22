require "base64"
require "json"
require "openssl"
require_relative "config"
require_relative "inbox"
require_relative "server"
require_relative "strict_json"

module ShopifyLedger
  class Webhook
    attr_reader :config

    TOPICS = %w[orders/updated refunds/create].freeze
    ORDER_GID = %r{\Agid://shopify/Order/[1-9][0-9]*\z}
    DELIVERY_ID = /\A[!-~]{1,255}\z/
    BodyTooLarge = Class.new(StandardError)

    def initialize(config, after_commit: nil)
      @config = config
      @inboxes = Hash.new { |cache, path| cache[path] = Inbox.new(Storage.new(path), keep_open: true) }
      # SHOPIFY_LEDGER_INBOX=postgres sends every delivery to SHOPIFY_LEDGER_POSTGRES_URL.
      if ENV["SHOPIFY_LEDGER_INBOX"] == "postgres"
        require_relative "postgres"
        @postgres = Postgres::Inbox.new(ENV.fetch("SHOPIFY_LEDGER_POSTGRES_URL"))
      end
      @after_commit = after_commit
    end

    def self.run(after_commit: nil)
      STDOUT.sync = true
      port = Integer(ENV.fetch("SHOPIFY_LEDGER_PORT", "9292"), 10)
      raise ArgumentError, "SHOPIFY_LEDGER_PORT must be between 0 and 65535" unless port.between?(0, 65_535)

      handler = new(Config.load, after_commit: after_commit)
      config = handler.config
      server = Server.new(handler, port: port, request_timeout: config.request_timeout,
                                   max_connections: config.max_connections,
                                   on_start: -> { puts "READY #{server.port}" })
      %w[INT TERM].each { |signal| Signal.trap(signal) { server.shutdown } }
      server.start
    end

    def call(request, response, notes, connection)
      body = receive_body(request, response, notes, connection)
      return unless body
      return respond(response, notes, 404, "not_found") unless request.path == "/webhooks"
      unless request.request_method == "POST"
        response["Allow"] = "POST"
        return respond(response, notes, 405, "method_not_allowed")
      end

      deliver(request, body, response, notes)
    end

    private

    # Reads at most max_body_bytes, whether the length is declared or chunked.
    # Returns nil after answering a request whose body cannot be used; that
    # connection is closed, so the rest is never read.
    def receive_body(request, response, notes, connection)
      limit = @config.max_body_bytes
      raise BodyTooLarge if request["content-length"].to_i > limit

      request.continue
      body = String.new(encoding: Encoding::BINARY)
      request.body do |chunk|
        raise WEBrick::HTTPStatus::RequestTimeout if connection.expired?
        raise BodyTooLarge if body.bytesize + chunk.bytesize > limit

        body << chunk
      end
      body
    rescue BodyTooLarge
      abandon(response, notes, 413, "body_too_large")
    rescue WEBrick::HTTPStatus::Error => error
      return abandon(response, notes, 408, "request_timeout") if connection.expired?

      abandon(response, notes, error.code, "bad_request")
    end

    def abandon(response, notes, status, reason)
      response.keep_alive = false
      respond(response, notes, status, reason)
      nil
    end

    def deliver(request, body, response, notes)
      signature = header(request, "x-shopify-hmac-sha256")
      return respond(response, notes, 401, "invalid_signature") unless signed?(body, signature)

      shop = header(request, "x-shopify-shop-domain")
      webhook_id = header(request, "x-shopify-webhook-id")
      topic = header(request, "x-shopify-topic")
      unless shop && webhook_id && DELIVERY_ID.match?(webhook_id) && TOPICS.include?(topic)
        return respond(response, notes, 400, "invalid_delivery_metadata")
      end
      return respond(response, notes, 403, "unconfigured_shop") unless @config.shop?(shop)

      payload = parse(body)
      order_id = order_gid(topic, payload) if payload.is_a?(Hash)
      return respond(response, notes, 400, "invalid_payload") unless order_id

      (@postgres || @inboxes[@config.database_for(shop)]).receive(shop: shop, webhook_id: webhook_id, topic: topic, order_id: order_id, after_commit: @after_commit)
      respond(response, notes, 200)
    rescue Inbox::IdentityConflict
      respond(response, notes, 409, "delivery_id_conflict")
    rescue SQLite3::BusyException, SQLite3::LockedException
      response["Retry-After"] = "1"
      respond(response, notes, 503, "storage_busy")
    rescue Storage::Replaced
      response["Retry-After"] = "60"
      respond(response, notes, 503, "storage_replaced")
    rescue StandardError => error
      raise unless defined?(PG::Error) && error.is_a?(PG::Error)

      # The delivery was not acknowledged, so Shopify retries it.
      response["Retry-After"] = "1"
      respond(response, notes, 503, "storage_unavailable")
    end

    def header(request, name)
      values = request.header.fetch(name, [])
      return unless values.length == 1

      value = values.first
      # WEBrick returns binary strings, which sqlite3 binds as BLOBs.
      value.encode(Encoding::UTF_8) if !value.empty? && value.ascii_only?
    end

    def signed?(body, signature)
      return false unless signature

      supplied = Base64.strict_decode64(signature)
      expected = OpenSSL::HMAC.digest("SHA256", @config.secret, body)
      return false unless supplied.bytesize == expected.bytesize

      difference = 0
      expected.each_byte.with_index { |byte, index| difference |= byte ^ supplied.getbyte(index) }
      difference.zero?
    rescue ArgumentError
      false
    end

    def parse(body)
      StrictJSON.parse(body)
    rescue JSON::ParserError
      nil
    end

    def order_gid(topic, payload)
      return numeric_order_gid(payload["order_id"]) if topic == "refunds/create"

      numeric_gid = numeric_order_gid(payload["id"])
      return numeric_gid unless payload.key?("admin_graphql_api_id")

      gid = payload["admin_graphql_api_id"]
      return unless gid.is_a?(String) && ORDER_GID.match?(gid)
      return if payload.key?("id") && numeric_gid != gid

      gid
    end

    def numeric_order_gid(value)
      "gid://shopify/Order/#{value}" if value.is_a?(Integer) && value.positive?
    end

    def respond(response, notes, status, error = nil)
      notes[:reason] = error || "ok"
      response.status = status
      response["Content-Type"] = "application/json"
      response.body = JSON.generate(error ? { error: error } : { status: "ok" })
    end
  end
end
