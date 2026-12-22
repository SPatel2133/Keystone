require_relative "../event_consumer/bundle"
require_relative "config"
require_relative "storage"

module ShopifyLedger
  module CLI
    def self.run(command, arguments, **hooks)
      STDOUT.sync = true
      return worker(arguments, hooks) if command == :worker

      return deliveries(arguments) if command == :deliveries
      return status(arguments) if command == :status
      return audit(arguments) if command == :audit
      return backup(arguments) if command == :backup
      return restore(arguments) if command == :restore
      if command == :maintain
        raise ArgumentError, "usage: bin/shopify-maintain" unless arguments.empty?

        require_relative "maintenance"
        begin
          config = Config.load
          puts JSON.generate(Maintenance.run(config, database: config.database_named(ENV["SHOPIFY_LEDGER_DATABASE"])))
        rescue SQLite3::BusyException, SQLite3::LockedException
          warn "shopify ledger: database is busy; retry maintenance during a quiet period"
          return 1
        end
        return 0
      end

      return reconcile_all if command == :reconcile && arguments == ["--all"]

      script = command == :summary ? "shopify-summary" : "reconcile"
      raise ArgumentError, "usage: bin/#{script} SHOP" unless arguments.size == 1

      shop = arguments.first
      config = Config.load
      config.api(shop)
      if command == :summary
        require_relative "payments"
        totals = Storage.new(config.database_for(shop)).connect { |db| Payments.summary(db, shop) }
        puts JSON.generate(shop: shop, totals: totals)
      else
        require_relative "reconciliation"
        puts JSON.generate(reconcile(config, shop))
      end
      0
    rescue StandardError => error
      warn "shopify ledger: #{error.class}: #{error.message}"
      1
    end

    # --once prints one outcome; --drain prints counts and stops when idle.
    # Both exit 1 when any delivery was deferred or parked.
    def self.worker(arguments, hooks)
      usage = "usage: bin/shopify-worker --once | --drain [--limit N] | --watch"
      limit = nil
      case arguments
      in ["--once"] | ["--watch"]
      in ["--drain"]
      in ["--drain", "--limit", String => count]
        limit = Integer(count, 10, exception: false)
        raise ArgumentError, usage unless limit&.between?(1, 1_000_000)
      else
        raise ArgumentError, usage
      end
      raise ArgumentError, usage if hooks.any? && arguments != ["--once"]

      require_relative "worker"
      config = Config.load
      # SHOPIFY_LEDGER_DATABASE names which routed database this worker drains.
      worker = Worker.new(config, database: config.database_named(ENV["SHOPIFY_LEDGER_DATABASE"]))
      if arguments == ["--once"]
        status = worker.run_once(**hooks)
        puts JSON.generate(status: status)
        return %w[retry parked].include?(status) ? 1 : 0
      end

      return watch(worker) if arguments == ["--watch"]

      counts = worker.drain(limit: limit)
      puts JSON.generate(counts)
      counts.values_at("retry", "parked").sum.zero? && counts["status"] != "storage_error" ? 0 : 1
    end

    # Reconciles every configured shop in order. One shop's failure is reported
    # and does not stop the others; the exit status is 1 if any shop failed.
    # Drains, then polls once a second. SIGTERM or SIGINT stops after the
    # current delivery, so a deploy never interrupts a commit.
    def self.watch(worker)
      stopping = false
      %w[TERM INT].each { |signal| Signal.trap(signal) { stopping = true } }
      totals = Hash.new(0)
      until stopping
        counts = worker.drain(limit: 100, stop: -> { stopping })
        %w[processed retry parked].each { |key| totals[key] += counts[key] }
        sleep 1 if counts["status"] != "limit" && !stopping
      end
      puts JSON.generate(totals.merge("status" => "stopped"))
      0
    end

    def self.reconcile(config, shop)
      reconciliation = Reconciliation.new(config)
      result = { shop: shop, synced_through: reconciliation.run(shop) }
      reconciliation.parked_orders.zero? ? result : result.merge(parked_orders: reconciliation.parked_orders)
    end

    def self.reconcile_all
      require_relative "reconciliation"
      config = Config.load
      results = config.shops.map do |shop|
        reconcile(config, shop)
      rescue StandardError => error
        { shop: shop, error: "#{error.class}: #{error.message}" }
      end
      puts JSON.generate(shops: results)
      results.any? { |result| result.key?(:error) } ? 1 : 0
    end

    def self.backup(arguments)
      require_relative "backup"
      raise ArgumentError, "usage: bin/shopify-backup DESTINATION" unless arguments.size == 1

      config = Config.load
      backup = Backup.new(config, database: config.database_named(ENV["SHOPIFY_LEDGER_DATABASE"]))
      puts JSON.generate(backup.create(arguments.first))
      0
    rescue Backup::Refused => error
      warn "shopify ledger: backup refused: #{error.message}"
      1
    end

    def self.restore(arguments)
      require_relative "restore"
      raise ArgumentError, "usage: bin/shopify-restore BACKUP" unless arguments.size == 1

      config = Config.load
      restore = Restore.new(config, database: config.database_named(ENV["SHOPIFY_LEDGER_DATABASE"]))
      puts JSON.generate(restore.run(arguments.first))
      0
    rescue Restore::Refused => error
      warn "shopify ledger: restore refused: #{error.message}"
      1
    end

    # Exit 0 when every shop is healthy, 2 when any shop needs attention.
    def self.status(arguments)
      arguments = arguments.dup
      prometheus = !arguments.delete("--prometheus").nil?
      raise ArgumentError, "usage: bin/shopify-status [--prometheus] [SHOP]" if arguments.size > 1

      require_relative "status"
      config = Config.load
      shops = arguments.empty? ? config.shops : arguments.each { |shop| config.api(shop) }
      report = Status.new(config).report(shops)
      if prometheus
        puts Status.prometheus(report)
      else
        puts JSON.generate(generated_at: Time.now.utc.iso8601, shops: report)
      end
      report.all? { |shop| shop[:health] == "ok" } ? 0 : 2
    end

    AUDIT_USAGE = "usage: bin/shopify-audit SHOP [--order ORDER_GID | --limit N]"

    def self.audit(arguments)
      require_relative "audit"
      shop, option, value, *extra = arguments
      raise ArgumentError, AUDIT_USAGE unless shop && extra.empty? && (option.nil? || value)

      config = Config.load
      config.api(shop)
      options = case option
                when nil then {}
                when "--order" then { order_id: value }
                when "--limit"
                  limit = Integer(value, exception: false)
                  raise ArgumentError, AUDIT_USAGE unless limit&.between?(1, 100_000)

                  { limit: limit }
                else raise ArgumentError, AUDIT_USAGE
                end
      puts JSON.generate(Audit.new(config).report(shop, **options))
      0
    end

    DELIVERIES_USAGE = "usage: bin/shopify-deliveries list SHOP [--state STATE] | retry SHOP WEBHOOK_ID"

    def self.deliveries(arguments)
      require_relative "deliveries"
      action, shop, *rest = arguments
      config = Config.load
      raise ArgumentError, DELIVERIES_USAGE unless shop

      config.api(shop)
      deliveries = Deliveries.new(config)
      case [action, rest.size]
      in ["list", 0] | ["list", 2]
        raise ArgumentError, DELIVERIES_USAGE unless rest.empty? || rest.first == "--state"

        state = rest.fetch(1, "pending")
        puts JSON.generate(shop: shop, state: state, deliveries: deliveries.list(shop, state))
      in ["retry", 1]
        puts JSON.generate(shop: shop, delivery: deliveries.retry(shop, rest.first))
      else
        raise ArgumentError, DELIVERIES_USAGE
      end
      0
    rescue Deliveries::Refused => error
      puts JSON.generate(shop: shop, webhook_id: rest&.first, refused: error.message)
      1
    end
  end
end
