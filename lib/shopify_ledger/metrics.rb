require_relative "log"

module ShopifyLedger
  # The webhook server's counters in Prometheus text format. Every label value
  # comes from a fixed set or the configuration, never from a request, so a
  # sender cannot create series without end.
  class Metrics
    ACK_BUCKETS = [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5].freeze
    GROUP_BUCKETS = [1, 2, 4, 8, 16, 32, 64, 128].freeze

    class Histogram
      def initialize(bounds)
        @bounds = bounds
        @buckets = Array.new(bounds.size, 0)
        @count = 0
        @sum = 0
      end

      def observe(value)
        @bounds.each_with_index { |bound, index| @buckets[index] += 1 if value <= bound }
        @count += 1
        @sum += value
      end

      def lines(name)
        @bounds.zip(@buckets).map { |bound, count| %(#{name}_bucket{le="#{bound}"} #{count}) } +
          [%(#{name}_bucket{le="+Inf"} #{@count}), "#{name}_sum #{@sum.round(6)}", "#{name}_count #{@count}"]
      end
    end

    # Set by the server, which owns the connections.
    attr_writer :connections

    def initialize
      @lock = Mutex.new
      @responses = Hash.new(0)
      @old_secrets = Hash.new(0)
      @acknowledgments = Histogram.new(ACK_BUCKETS)
      @groups = Histogram.new(GROUP_BUCKETS)
      @in_progress = 0
      @connections = -> { 0 }
    end

    def started = @lock.synchronize { @in_progress += 1 }
    def finished = @lock.synchronize { @in_progress -= 1 }

    def response(route:, status:, reason:, shop:)
      @lock.synchronize { @responses[[route, status, reason, shop]] += 1 }
    end

    def old_secret(shop) = @lock.synchronize { @old_secrets[shop] += 1 }
    def acknowledged(seconds) = @lock.synchronize { @acknowledgments.observe(seconds) }
    def group(size) = @lock.synchronize { @groups.observe(size) }

    def render
      @lock.synchronize do
        [
          *family("shopify_webhook_responses_total", "counter", "Responses sent", response_lines),
          *family("shopify_webhook_old_secret_total", "counter", "Signed requests that used an older client secret",
                  @old_secrets.map { |shop, count| %(shopify_webhook_old_secret_total{shop="#{shop}"} #{count}) }),
          *family("shopify_webhook_acknowledgment_seconds", "histogram", "Time from a webhook's first byte to its response",
                  @acknowledgments.lines("shopify_webhook_acknowledgment_seconds")),
          *family("shopify_webhook_group_size", "histogram", "Deliveries stored by one commit",
                  @groups.lines("shopify_webhook_group_size")),
          *family("shopify_webhook_requests_in_progress", "gauge", "Requests being received or answered, including this one",
                  ["shopify_webhook_requests_in_progress #{@in_progress}"]),
          *family("shopify_webhook_connections", "gauge", "Open connections",
                  ["shopify_webhook_connections #{@connections.call}"]),
          *family("shopify_webhook_log_lines_dropped_total", "counter", "Log lines dropped because stderr was not read",
                  ["shopify_webhook_log_lines_dropped_total #{Log.dropped}"])
        ].join("\n") << "\n"
      end
    end

    private

    def family(name, type, help, samples) = ["# HELP #{name} #{help}", "# TYPE #{name} #{type}", *samples]

    # Shop names are validated by Config, so no label value needs escaping.
    def response_lines
      @responses.map do |(route, status, reason, shop), count|
        %(shopify_webhook_responses_total{route="#{route}",status="#{status}",reason="#{reason}",shop="#{shop}"} #{count})
      end
    end
  end
end
