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

      def initialize(socket, lock)
        @socket = socket
        @lock = lock
      end

      # Only reading is shut down, so a late request can still be told why.
      def receive_within(seconds) = limit(seconds, Socket::SHUT_RD)

      # A client that never reads its responses would otherwise block the writer.
      def send_within(seconds) = limit(seconds, Socket::SHUT_RDWR)

      def rest = @lock.synchronize { @at = nil }
      def expired? = @lock.synchronize { @expired == true }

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
          @at = Deadlines.now + seconds
        end
      end
    end

    def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def initialize
      @lock = Mutex.new
      @connections = {}.compare_by_identity
    end

    def add(socket)
      @lock.synchronize do
        @sweeper ||= Thread.new { sweep }
        @connections[socket] = Connection.new(socket, @lock)
      end
    end

    def remove(connection) = @lock.synchronize { @connections.delete(connection.socket) }
    def size = @lock.synchronize { @connections.size }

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
