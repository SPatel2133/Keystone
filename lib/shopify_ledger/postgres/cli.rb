require "json"
require "socket"

module ShopifyLedger
  module Postgres
    USAGE = "usage: bin/shopify-pg-worker --once | --drain [--limit N] | --watch | reconcile SHOP|--all | " \
            "status [--prometheus] [SHOP...] | summary SHOP | audit SHOP [--order ORDER_GID | --limit N] | " \
            "deliveries list SHOP [--state STATE] | deliveries retry SHOP WEBHOOK_ID".freeze

    def self.cli(arguments, **hooks)
      url = ENV.fetch("SHOPIFY_LEDGER_POSTGRES_URL") { raise ArgumentError, "set SHOPIFY_LEDGER_POSTGRES_URL" }
      db = Database.new(url).migrate
      owner = ENV.fetch("SHOPIFY_LEDGER_WORKER_ID", "#{Socket.gethostname}:#{Process.pid}")
      worker = Worker.new(Config.load, db, owner: owner)
      case arguments
      in ["--once"]
        status = worker.run_once(**hooks)
        puts JSON.generate(status: status)
        %w[retry parked].include?(status) ? 1 : 0
      in ["--drain"] if hooks.empty?
        drain(worker, limit: nil)
      in ["--drain", "--limit", String => count] if hooks.empty?
        drain(worker, limit: positive(count, 1_000_000))
      in ["--watch"] if hooks.empty?
        require_relative "../cli"
        ShopifyLedger::CLI.watch(worker)
      in ["reconcile", "--all"]
        reconcile_all(db)
      in ["reconcile", String => shop]
        puts JSON.generate(reconcile(db, Config.load, shop))
        0
      in ["status", *options]
        status(db, options)
      in ["audit", String => shop, *options]
        audit(db, shop, options)
      in ["deliveries", "list", String => shop, *options]
        list(db, shop, options)
      in ["deliveries", "retry", String => shop, String => webhook_id]
        retry_delivery(db, shop, webhook_id)
      in ["summary", String => shop]
        Config.load.api(shop)
        puts JSON.generate(shop: shop, totals: Payments.summary(db, shop))
        0
      else
        raise ArgumentError, USAGE
      end
    ensure
      db&.close
    end

    def self.positive(text, most)
      number = Integer(text, 10, exception: false)
      raise ArgumentError, USAGE unless number&.between?(1, most)

      number
    end

    # As with --watch, SIGTERM or SIGINT lets the running fetches finish.
    def self.drain(worker, limit:)
      stopping = false
      %w[TERM INT].each { |signal| Signal.trap(signal) { stopping = true } }
      counts = worker.drain(limit: limit, stop: -> { stopping })
      puts JSON.generate(counts)
      counts.values_at("retry", "parked").sum.zero? && counts["status"] != "storage_error" ? 0 : 1
    end

    def self.reconcile(db, config, shop)
      require_relative "../reconciliation"
      config.api(shop)
      reconciliation = Reconciliation.new(config, store: Store.new(db))
      result = { shop: shop, synced_through: reconciliation.run(shop) }
      reconciliation.parked_orders.zero? ? result : result.merge(parked_orders: reconciliation.parked_orders)
    end

    # One shop's failure is reported and does not stop the others.
    def self.reconcile_all(db)
      config = Config.load
      results = config.shops.map do |shop|
        reconcile(db, config, shop)
      rescue StandardError => error
        { shop: shop, error: "#{error.class}: #{error.message}" }
      end
      puts JSON.generate(shops: results)
      results.any? { |result| result.key?(:error) } ? 1 : 0
    end

    def self.status(db, arguments)
      require_relative "../status"
      prometheus = arguments.include?("--prometheus")
      shops = arguments - ["--prometheus"]
      config = Config.load
      shops = config.shops if shops.empty?
      shops.each { |shop| config.api(shop) }
      report = Status.new(config, store: Store.new(db)).report(shops)
      if prometheus
        puts Status.prometheus(report)
      else
        puts JSON.generate(generated_at: Time.now.utc.iso8601, shops: report)
      end
      report.all? { |shop| shop[:health] == "ok" } ? 0 : 2
    end

    def self.audit(db, shop, arguments)
      require_relative "../audit"
      options = case arguments
                in [] then {}
                in ["--order", String => order] then { order_id: order }
                in ["--limit", String => limit] then { limit: positive(limit, 100_000) }
                else raise ArgumentError, USAGE
                end
      config = Config.load
      config.api(shop)
      puts JSON.generate(Audit.new(config, store: Store.new(db)).report(shop, **options))
      0
    end

    def self.list(db, shop, arguments)
      require_relative "../deliveries"
      state = case arguments
              in [] then "pending"
              in ["--state", String => named] then named
              in [String => named] then named
              else raise ArgumentError, USAGE
              end
      config = Config.load
      config.api(shop)
      deliveries = Deliveries.new(config, store: Store.new(db)).list(shop, state)
      puts JSON.generate(shop: shop, state: state, deliveries: deliveries)
      0
    end

    def self.retry_delivery(db, shop, webhook_id)
      require_relative "../deliveries"
      config = Config.load
      config.api(shop)
      delivery = Deliveries.new(config, store: Store.new(db)).retry(shop, webhook_id)
      # The delivery's fields also stay at the top level, where scripts read them.
      puts JSON.generate(delivery.merge(shop: shop, delivery: delivery))
      0
    rescue Deliveries::Refused => error
      puts JSON.generate(shop: shop, webhook_id: webhook_id, refused: error.message)
      warn "shopify ledger: #{error.class}: #{error.message}"
      1
    end
  end
end
