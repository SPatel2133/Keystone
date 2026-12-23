require "ipaddr"
require "json"
require "webrick"
require_relative "deadlines"
require_relative "log"

module ShopifyLedger
  # WEBrick with its request loop replaced. WEBrick's own limits each read but
  # not the whole request, reads an unrouted request's body without bound, and
  # names itself and its errors in the pages it sends.
  #
  # The handler is called with each request it can parse, the response, a hash of
  # notes about the exchange and the connection. It must read the whole body before it
  # answers on a connection that stays open.
  class Server < WEBrick::HTTPServer
    # Reachable only from this machine, unless a setting says otherwise.
    LOOPBACK = "127.0.0.1".freeze

    # WEBrick's own messages, kept in the same one-line format.
    class Messages
      def <<(text) = Log.event("server_error", detail: text.to_s.strip)
    end

    # The server stops when something is pushed to the stop_on queue, which is
    # safe to do from a signal handler.
    def initialize(handler, port:, request_timeout:, max_connections:, shutdown_timeout:, stop_on:, on_start:, address: LOOPBACK)
      super(BindAddress: address, Port: port, AccessLog: [], ServerSoftware: "shopify-ledger",
            Logger: WEBrick::Log.new(Messages.new, WEBrick::Log::ERROR),
            RequestTimeout: request_timeout, MaxClients: max_connections,
            StartCallback: -> { listen_for_stop(stop_on, on_start) })
      @shutdown_timeout = shutdown_timeout
      @late = []
      @handler = handler
      @deadlines = Deadlines.new
      @metrics = handler.metrics
      @metrics.connections = -> { @deadlines.size }
    end

    # Runs a handler until SIGINT or SIGTERM, on the address in
    # SHOPIFY_LEDGER_BIND and the port in the named variable.
    def self.run(handler, port_variable:, default_port:)
      STDOUT.sync = true
      port = Integer(ENV.fetch(port_variable, default_port.to_s), 10)
      raise ArgumentError, "#{port_variable} must be between 0 and 65535" unless port.between?(0, 65_535)

      address = IPAddr.new(ENV.fetch("SHOPIFY_LEDGER_BIND", LOOPBACK)).to_s
      config = handler.config
      signals = Thread::Queue.new
      %w[INT TERM].each { |signal| Signal.trap(signal) { signals << signal } }
      server = new(handler, address: address, port: port, request_timeout: config.request_timeout,
                            max_connections: config.max_connections, shutdown_timeout: config.shutdown_timeout,
                            stop_on: signals, on_start: -> { puts "READY #{server.port}" })
      Log.write_in_background!
      server.start
    rescue IPAddr::Error
      raise ArgumentError, "SHOPIFY_LEDGER_BIND must be an IP address"
    ensure
      Log.flush(1)
    end

    def port = listeners.fetch(0).addr.fetch(1)

    # Returns once every request received before the stop has been answered.
    def start
      super
      @late.each(&:join)
    end

    # WEBrick calls this on a new thread for each connection.
    def run(socket)
      connection = @deadlines.add(socket)
      # The first request's time starts at accept, so silence counts against it.
      connection.receive_within(request_timeout)
      while request_waiting?(socket)
        break unless exchange(socket, connection)
      end
    rescue IOError, SystemCallError
      nil # The client went away.
    ensure
      @deadlines.remove(connection) if connection
    end

    private

    def request_timeout = @config[:RequestTimeout]

    def listen_for_stop(stop_on, on_start)
      Thread.new do
        stop_on.pop
        stop_gracefully
      end
      on_start.call
    end

    # Requests still arriving get most of the time there is; a client that has
    # not finished by then is told so, and the process exits regardless.
    def stop_gracefully
      @stopping = true
      Thread.new do
        sleep @shutdown_timeout
        force_exit
      end
      @deadlines.cap(receive: @shutdown_timeout * 0.6, send: @shutdown_timeout * 0.8)
      Log.event("server_stopping", connections: @deadlines.size)
      shutdown
    end

    def force_exit
      Log.event("server_stop_forced", connections: @deadlines.size)
      Log.flush(0.5)
      exit!(1)
    end

    # Connections the system accepted but WEBrick had not yet taken carry
    # requests already received too, so they are served before the port closes.
    def cleanup_listener
      @listeners.each do |listener|
        while @late.size < @config[:MaxClients] && (socket = accept_client(listener))
          @late << serve_late(socket)
        end
      end
      super
    end

    # Not start_thread, which would wait for one of WEBrick's connection slots.
    def serve_late(socket)
      Thread.new do
        run(socket)
      ensure
        socket.close
      end
    end

    # Waits for the first byte of a request, for at most the request timeout.
    def request_waiting?(socket)
      limit = Deadlines.now + request_timeout
      # Bytes already here are served even while stopping, so they come first.
      until socket.to_io.wait_readable(0.1)
        return false if @stopping || Deadlines.now >= limit
      end
      !socket.eof?
    end

    # Returns whether the connection can carry another request.
    def exchange(socket, connection)
      @metrics.started
      request = WEBrick::HTTPRequest.new(@config)
      response = WEBrick::HTTPResponse.new(@config)
      notes = { started: Deadlines.now }
      connection.receive_within(request_timeout) if connection.at.nil?
      return false unless answer(socket, request, response, notes, connection)

      response.keep_alive = false unless request.keep_alive? && !@stopping
      connection.send_within(request_timeout)
      response.send_response(socket)
      connection.rest
      record(response.status, notes)
      response.keep_alive?
    ensure
      @metrics.finished
    end

    # One line and one count for every response, however the request went.
    def record(status, notes)
      seconds = Deadlines.now - notes[:started]
      route = notes.fetch(:route, "unparsed")
      @metrics.response(route: route, status: status, reason: notes[:reason], shop: notes[:shop])
      @metrics.acknowledged(seconds) if route == "webhooks"
      Log.event("webhook_response", status: status, reason: notes[:reason], route: route,
                                    ms: (seconds * 1000).round(1), **notes.slice(:shop, :webhook_id, :old_secret, :error))
    end

    # False when there is nothing to answer.
    def answer(socket, request, response, notes, connection)
      case parse(socket, request, response, notes, connection)
      when :parsed then @handler.call(request, response, notes, connection)
      when :unreadable then return false
      end
      true
    rescue StandardError => error
      notes[:error] = "#{error.class}: #{error.message}"
      reject(response, notes, 500, "internal_error")
    end

    def parse(socket, request, response, notes, connection)
      request.parse(socket)
      response.request_method = request.request_method
      response.request_uri = request.request_uri
      response.request_http_version = request.http_version
      response.keep_alive = request.keep_alive?
      :parsed
    rescue StandardError => error
      return :unreadable unless request.request_line

      status = error.is_a?(WEBrick::HTTPStatus::Error) ? error.code : 400
      status = 408 if connection.expired?
      reject(response, notes, status, status == 408 ? "request_timeout" : "bad_request")
    end

    def reject(response, notes, status, reason)
      notes[:reason] = reason
      response.keep_alive = false
      response.status = status
      response["Content-Type"] = "application/json"
      response.body = JSON.generate(error: reason)
    end
  end
end
