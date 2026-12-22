require "json"
require "time"

module ShopifyLedger
  # One JSON object per line on stderr. Callers pass identifiers and outcomes
  # only: never tokens, secrets or webhook bodies.
  module Log
    # Lines that may wait for a slow reader before further ones are dropped.
    BACKLOG = 10_000
    @dropped = 0

    class << self
      attr_reader :dropped

      def event(name, **fields)
        # Error messages can carry bytes that JSON refuses.
        fields = fields.transform_values { |value| value.is_a?(String) ? value.dup.force_encoding(Encoding::UTF_8).scrub : value }
        write(JSON.generate({ event: name, at: Time.now.utc.iso8601 }.merge(fields)))
      end

      # For a server: a full stderr pipe must not stop requests being answered.
      def write_in_background!
        lines = @lines = Thread::Queue.new
        @writer = Thread.new do
          while (line = lines.pop)
            put(line)
          end
        end
      end

      # Waits at most this long for queued lines to be written.
      def flush(seconds)
        @lines&.close
        @writer&.join(seconds)
      end

      private

      def write(line)
        return put(line) unless @lines
        return @dropped += 1 if @lines.size >= BACKLOG

        @lines << line
      rescue ClosedQueueError
        nil # Shutting down.
      end

      def put(line)
        $stderr.puts(line)
      rescue IOError, SystemCallError
        nil
      end
    end
  end
end
