require "base64"
require "json"
require "openssl"
require_relative "config"
require_relative "health"
require_relative "inbox"
require_relative "metrics"
require_relative "server"
require_relative "strict_json"

module ShopifyLedger
  class Webhook
    attr_reader :config, :metrics

    TOPICS = %w[orders/updated refunds/create].freeze
    ORDER_GID = %r{\Agid://shopify/Order/[1-9][0-9]*\z}
    DELIVERY_ID = /\A[!-~]{1,255}\z/
    BodyTooLarge = Class.new(StandardError)

    def initialize(config, after_commit: nil)
      @config = config
      @metrics = Metrics.new
      @inboxes = config.all_databases.to_h do |path|
        [path, Inbox.new(Storage.new(path), keep_open: true, on_group: ->(size) { @metrics.group(size) })]
      end
      # SHOPIFY_LEDGER_INBOX=postgres sends every delivery to SHOPIFY_LEDGER_POSTGRES_URL.
      if ENV["SHOPIFY_LEDGER_INBOX"] == "postgres"
        require_relative "postgres"
        postgres_url = ENV.fetch("SHOPIFY_LEDGER_POSTGRES_URL")
        @postgres = Postgres::Inbox.new(postgres_url, on_group: ->(size) { @metrics.group(size) })
      end
      @health = Health.new(config, postgres_url: postgres_url)
      @after_commit = after_commit
    end

    def self.run(after_commit: nil)
      STDOUT.sync = true
      port = Integer(ENV.fetch("SHOPIFY_LEDGER_PORT", "9292"), 10)
      raise ArgumentError, "SHOPIFY_LEDGER_PORT must be between 0 and 65535" unless port.between?(0, 65_535)

      handler = new(Config.load, after_commit: after_commit)
      config = handler.config
      signals = Thread::Queue.new
      %w[INT TERM].each { |signal| Signal.trap(signal) { signals << signal } }
      server = Server.new(handler, port: port, request_timeout: config.request_timeout,
                                   max_connections: config.max_connections,
                                   shutdown_timeout: config.shutdown_timeout, stop_on: signals,
                                   on_start: -> { puts "READY #{server.port}" })
      Log.write_in_background!
      server.start
    ensure
      Log.flush(1)
    end

    def call(request, response, notes, connection)
      identify(request, notes)
      body = receive_body(request, response, notes, connection)
      return unless body

      case request.path
      when "/webhooks"
        return refuse_method(response, notes, "POST") unless request.request_method == "POST"

        deliver(request, body, response, notes)
      when "/healthz", "/metrics"
        return refuse_method(response, notes, "GET, HEAD") unless %w[GET HEAD].include?(request.request_method)

        request.path == "/healthz" ? report_health(response, notes) : report_metrics(response, notes)
      else
        respond(response, notes, 404, "not_found")
      end
    end

    private

    ROUTES = { "/webhooks" => "webhooks", "/healthz" => "healthz", "/metrics" => "metrics" }.freeze
    private_constant :ROUTES

    # What the log may say about a request. Only a configured shop and a
    # well-formed ID are repeated; anything else a sender chose is left out.
    def identify(request, notes)
      notes[:route] = ROUTES.fetch(request.path, "other")
      shop = header(request, "x-shopify-shop-domain")
      notes[:shop] = shop if shop && @config.shop?(shop)
      webhook_id = header(request, "x-shopify-webhook-id")
      notes[:webhook_id] = webhook_id if webhook_id && DELIVERY_ID.match?(webhook_id)
    end

    def refuse_method(response, notes, allowed)
      response["Allow"] = allowed
      respond(response, notes, 405, "method_not_allowed")
    end

    def report_health(response, notes)
      return respond(response, notes, 200) if @health.usable?

      response["Retry-After"] = "5"
      respond(response, notes, 503, "ledger_unusable")
    end

    def report_metrics(response, notes)
      notes[:reason] = "ok"
      response.status = 200
      response["Content-Type"] = "text/plain; version=0.0.4"
      response.body = @metrics.render
    end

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
      secret = signing_secret(body, signature)
      return respond(response, notes, 401, "invalid_signature") unless secret

      note_old_secret(notes) if secret.positive?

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

      store(response, notes, shop: shop, webhook_id: webhook_id, topic: topic, order_id: order_id)
    end

    def store(response, notes, **delivery)
      database = @postgres ? :postgres : @config.database_for(delivery[:shop])
      inbox = @postgres || @inboxes.fetch(database)
      stored = inbox.receive(**delivery, after_commit: @after_commit)
      @health.recovered!(database)
      respond(response, notes, 200)
      notes[:reason] = stored ? "stored" : "duplicate"
    rescue Inbox::IdentityConflict
      respond(response, notes, 409, "delivery_id_conflict")
    rescue SQLite3::BusyException, SQLite3::LockedException
      unstored(response, notes, "storage_busy")
    rescue Storage::Replaced => error
      @health.failed!(database)
      unstored(response, notes, "storage_replaced", error: error, retry_after: 60)
    rescue StandardError => error
      # A full disk, a damaged or foreign file, a lost database server. The
      # sender learns only that it should try again; the log says what failed.
      @health.failed!(database)
      unstored(response, notes, "storage_unavailable", error: error)
    end

    # The delivery was not acknowledged, so Shopify retries it.
    def unstored(response, notes, reason, error: nil, retry_after: 1)
      notes[:error] = "#{error.class}: #{error.message}" if error
      response["Retry-After"] = retry_after.to_s
      respond(response, notes, 503, reason)
    end

    def header(request, name)
      values = request.header.fetch(name, [])
      return unless values.length == 1

      value = values.first
      # WEBrick returns binary strings, which sqlite3 binds as BLOBs.
      value.encode(Encoding::UTF_8) if !value.empty? && value.ascii_only?
    end

    # The position of the secret that signed the body, or nil. Every secret is
    # compared, each in constant time, so the time taken does not say which.
    def signing_secret(body, signature)
      return unless signature

      supplied = Base64.strict_decode64(signature)
      matches = @config.secrets.map do |secret|
        expected = OpenSSL::HMAC.digest("SHA256", secret, body)
        supplied.bytesize == expected.bytesize && OpenSSL.fixed_length_secure_compare(expected, supplied)
      end
      matches.index(true)
    rescue ArgumentError
      nil
    end

    # Once nothing is counted here, the older secret can leave the configuration.
    def note_old_secret(notes)
      notes[:old_secret] = true
      @metrics.old_secret(notes[:shop])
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
