require_relative "config"
require_relative "log"
require_relative "metrics"
require_relative "server"
require_relative "status"

module ShopifyLedger
  # Serves what bin/shopify-status --prometheus prints over HTTP, for a scraper
  # that cannot run a command. Each scrape reads the ledger afresh.
  class Exporter
    attr_reader :config, :metrics

    # A scraper gives up after a few seconds, so a stuck database must too.
    TIMEOUTS = { lock_timeout: 1000, statement_timeout: 5000 }.freeze

    def self.run
      config = Config.load
      if ENV["SHOPIFY_LEDGER_INBOX"] == "postgres"
        require_relative "postgres"
        url = ENV.fetch("SHOPIFY_LEDGER_POSTGRES_URL")
        Postgres::Database.new(url).migrate.close
        store = Postgres::Store.new(Postgres::Database.new(url, **TIMEOUTS))
      end
      Server.run(new(config, store: store), port_variable: "SHOPIFY_LEDGER_EXPORTER_PORT", default_port: 9293)
    end

    def initialize(config, store: nil)
      @config = config
      @status = Status.new(config, store: store)
      @metrics = Metrics.new
      # A PostgreSQL connection serves one thread at a time.
      @lock = Mutex.new
    end

    def call(request, response, notes, _connection)
      notes[:route] = "other"
      return refuse(response, notes, 405, "method_not_allowed") unless %w[GET HEAD].include?(request.request_method)
      return refuse(response, notes, 404, "not_found") unless request.path == "/metrics"

      notes[:route] = "metrics"
      response.body = @lock.synchronize { Status.prometheus(@status.report(@config.shops)) } << "\n"
      response["Content-Type"] = "text/plain; version=0.0.4"
      response.status = 200
      notes[:reason] = "ok"
    rescue StandardError => error
      notes[:error] = "#{error.class}: #{error.message}"
      refuse(response, notes, 503, "ledger_unreadable")
    end

    private

    # The rest of the request is never read, so the connection cannot be kept.
    def refuse(response, notes, status, reason)
      notes[:reason] = reason
      response.keep_alive = false
      response.status = status
      response["Content-Type"] = "application/json"
      response.body = JSON.generate(error: reason)
    end
  end
end
