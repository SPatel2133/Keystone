require "json"
require "uri"

module ShopifyLedger
  class Config
    API_VERSION = "2026-10".freeze
    API_PATH = "/admin/api/#{API_VERSION}/graphql.json".freeze
    SHOP = /\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.myshopify\.com\z/

    DEFAULT_MAX_ATTEMPTS = 12

    DEFAULT_API_ATTEMPTS = 3

    DEFAULT_API_READ_TIMEOUT = 10

    MAX_WORKER_CONCURRENCY = 64

    # The webhook server's limits. An order payload grows by a few kilobytes per
    # line item, so the body cap leaves room for orders with many hundreds.
    # Shopify gives up after about 5 s, so a slower request is already lost.
    DEFAULT_REQUEST_TIMEOUT = 5
    DEFAULT_MAX_BODY_BYTES = 5 * 1024 * 1024
    DEFAULT_MAX_CONNECTIONS = 100
    DEFAULT_SHUTDOWN_TIMEOUT = 10

    # The current client secret plus the ones it is replacing.
    MAX_SECRETS = 3

    attr_reader :database, :secrets, :max_attempts, :api_attempts, :api_read_timeout, :path,
                :worker_concurrency, :worker_shop_concurrency,
                :request_timeout, :max_body_bytes, :max_connections, :shutdown_timeout

    def self.load
      read(ENV.fetch("SHOPIFY_LEDGER_CONFIG"))
    rescue KeyError, JSON::ParserError => error
      raise ArgumentError, "invalid Shopify ledger configuration (#{error.class})"
    end

    def self.read(path)
      path = File.expand_path(path)
      new(JSON.parse(File.read(path)), File.dirname(path), path: path)
    rescue JSON::ParserError => error
      raise ArgumentError, "invalid Shopify ledger configuration (#{error.class})"
    end

    def initialize(data, directory, path: nil)
      raise ArgumentError, "configuration must be a JSON object" unless data.is_a?(Hash)

      @path = path&.freeze
      @database = File.expand_path(required_string(data, "database"), directory).freeze
      @secrets = secret_list(data).freeze
      @max_attempts = data.fetch("max_attempts", DEFAULT_MAX_ATTEMPTS)
      unless @max_attempts.is_a?(Integer) && @max_attempts.between?(1, 1000)
        raise ArgumentError, "max_attempts must be an integer from 1 to 1000"
      end
      @api_attempts = data.fetch("api_attempts", DEFAULT_API_ATTEMPTS)
      unless @api_attempts.is_a?(Integer) && @api_attempts.between?(1, 10)
        raise ArgumentError, "api_attempts must be an integer from 1 to 10"
      end
      @api_read_timeout = data.fetch("api_read_timeout", DEFAULT_API_READ_TIMEOUT)
      unless @api_read_timeout.is_a?(Numeric) && @api_read_timeout.between?(0.05, 60)
        raise ArgumentError, "api_read_timeout must be a number of seconds from 0.05 to 60"
      end
      # Orders one worker process fetches at the same time, and how many of
      # those slots a single shop can hold: half, unless configured.
      @worker_concurrency = data.fetch("worker_concurrency", 1)
      unless @worker_concurrency.is_a?(Integer) && @worker_concurrency.between?(1, MAX_WORKER_CONCURRENCY)
        raise ArgumentError, "worker_concurrency must be an integer from 1 to #{MAX_WORKER_CONCURRENCY}"
      end
      @worker_shop_concurrency = data.fetch("worker_shop_concurrency", (@worker_concurrency / 2.0).ceil)
      unless @worker_shop_concurrency.is_a?(Integer) && @worker_shop_concurrency.between?(1, @worker_concurrency)
        raise ArgumentError, "worker_shop_concurrency must be an integer from 1 to worker_concurrency"
      end
      @request_timeout = number(data, "request_timeout", DEFAULT_REQUEST_TIMEOUT, 0.1..60)
      @max_body_bytes = integer(data, "max_body_bytes", DEFAULT_MAX_BODY_BYTES, 1024..(64 * 1024 * 1024))
      @max_connections = integer(data, "max_connections", DEFAULT_MAX_CONNECTIONS, 1..1000)
      @shutdown_timeout = number(data, "shutdown_timeout", DEFAULT_SHUTDOWN_TIMEOUT, 1..60)
      named = data.fetch("databases", {})
      unless named.is_a?(Hash) && named.all? { |name, path| name.is_a?(String) && path.is_a?(String) && !path.empty? }
        raise ArgumentError, "databases must map names to paths"
      end
      @databases = named.transform_values { |path| File.expand_path(path, directory).freeze }.freeze
      shops = data["shops"]
      raise ArgumentError, "configure at least one shop" unless shops.is_a?(Hash) && !shops.empty?

      @shops = shops.each_with_object({}) do |(shop, settings), routes|
        unless SHOP.match?(shop) && settings.is_a?(Hash)
          raise ArgumentError, "invalid shop configuration"
        end

        token = required_string(settings, "token")
        endpoint = settings.fetch("endpoint", "https://#{shop}#{API_PATH}")
        validate_endpoint(endpoint, shop)
        route = settings["database"]
        raise ArgumentError, "shop #{shop} names an unknown database" unless route.nil? || @databases.key?(route)

        routes[shop] = { "endpoint" => endpoint.freeze, "token" => token.freeze,
                         "database" => route ? @databases[route] : @database }.freeze
      end.freeze
    end

    def shops
      @shops.keys
    end

    # The SQLite file that holds a shop's inbox and ledger. Unrouted shops use
    # the top-level database.
    def database_for(shop)
      @shops[shop]&.fetch("database") || @database
    end

    def database_named(name)
      return @database if name.nil?

      @databases.fetch(name) { raise ArgumentError, "unknown database #{name.inspect}" }
    end

    def all_databases
      [@database, *@databases.values].uniq
    end

    def shop?(shop)
      @shops.key?(shop)
    end

    def api(shop)
      @shops.fetch(shop) { raise ArgumentError, "shop is not configured" }
    end

    private

    def number(data, key, default, range)
      value = data.fetch(key, default)
      return value if value.is_a?(Numeric) && range.cover?(value)

      raise ArgumentError, "#{key} must be a number from #{range.min} to #{range.max}"
    end

    def integer(data, key, default, range)
      value = data.fetch(key, default)
      return value if value.is_a?(Integer) && range.cover?(value)

      raise ArgumentError, "#{key} must be an integer from #{range.min} to #{range.max}"
    end

    # "secret" is one string, or a list with the current one first.
    def secret_list(data)
      values = data["secret"]
      values = [values] unless values.is_a?(Array)
      unless values.size.between?(1, MAX_SECRETS)
        raise ArgumentError, "secret must be a string or a list of 1 to #{MAX_SECRETS} strings"
      end

      values.map { |value| required_string({ "secret" => value }, "secret").dup.freeze }
    end

    def required_string(data, key)
      value = data[key]
      unless value.is_a?(String) && !value.strip.empty? && !value.match?(/[[:cntrl:]]/)
        raise ArgumentError, "invalid configuration field #{key}"
      end

      value
    end

    def validate_endpoint(endpoint, shop)
      uri = URI.parse(endpoint) if endpoint.is_a?(String)
      if uri && uri.path == API_PATH && !uri.userinfo && !uri.query && !uri.fragment
        return if uri.scheme == "https" && uri.host == shop && uri.port == 443
        return if ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] == "1" &&
                  uri.scheme == "http" && uri.host == "127.0.0.1" && uri.port.between?(1, 65_535)
      end
      raise ArgumentError, "invalid Admin API endpoint for configured shop"
    rescue URI::InvalidURIError
      raise ArgumentError, "invalid Admin API endpoint for configured shop"
    end
  end
end
