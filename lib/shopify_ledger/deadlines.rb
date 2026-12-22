require "socket"

module ShopifyLedger
  # Overall time limits for sockets. A timeout per read lets a client that sends
  # one byte at a time hold a connection for as long as it likes, so one thread
  # watches every connection and shuts down the ones that are past their limit,
  # which wakes whatever is blocked on them.
  class Deadlines
    SWEEP = 0.1

    class Connection
      attr_reader :socket, :at, :how

      def initialize(socket, lock, latest)
        @socket = socket
        @lock = lock
        @latest = latest
      end

      # Only reading is shut down, so a late request can still be told why.
      def receive_within(seconds) = limit(seconds, Socket::SHUT_RD)

      # A client that never reads its responses would otherwise block the writer.
      def send_within(seconds) = limit(seconds, Socket::SHUT_RDWR)

      def rest = @lock.synchronize { @at = nil }
      def expired? = @lock.synchronize { @expired == true }

      # The caller holds the lock.
      def cap(latest)
        @at = [@at, latest[@how]].min if @at
      end

      # Only the sweeper calls this, holding the lock.
      def expire_if_due(now)
        return unless @at && now >= @at

        @at = nil
        @expired = true
        @socket.shutdown(@how)
      rescue IOError, SystemCallError
        nil # The client closed first.
      end

      private

      def limit(seconds, how)
        @lock.synchronize do
          @how = how
          @at = [Deadlines.now + seconds, @latest[how]].compact.min
        end
      end
    end

    def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def initialize
      @lock = Mutex.new
      @connections = {}.compare_by_identity
      # No deadline of either kind may be later than these.
      @latest = {}
    end

    def add(socket)
      @lock.synchronize do
        @sweeper ||= Thread.new { sweep }
        @connections[socket] = Connection.new(socket, @lock, @latest)
      end
    end

    def remove(connection) = @lock.synchronize { @connections.delete(connection.socket) }
    def size = @lock.synchronize { @connections.size }

    # For shutdown: every read, including those already waiting, ends within
    # receive seconds, and every response is sent within send seconds.
    def cap(receive:, send:)
      @lock.synchronize do
        now = Deadlines.now
        @latest[Socket::SHUT_RD] = now + receive
        @latest[Socket::SHUT_RDWR] = now + send
        @connections.each_value { |connection| connection.cap(@latest) }
      end
    end

    private

    def sweep
      loop do
        sleep SWEEP
        @lock.synchronize do
          now = Deadlines.now
          @connections.each_value { |connection| connection.expire_if_due(now) }
        end
      end
    end
  end
end
