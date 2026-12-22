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
    # WEBrick's own messages, kept in the same one-line format.
    class Messages
      def <<(text) = Log.event("server_error", detail: text.to_s.strip)
    end

    def initialize(handler, port:, request_timeout:, max_connections:, on_start:)
      super(BindAddress: "127.0.0.1", Port: port, AccessLog: [], ServerSoftware: "shopify-ledger",
            Logger: WEBrick::Log.new(Messages.new, WEBrick::Log::ERROR),
            RequestTimeout: request_timeout, MaxClients: max_connections, StartCallback: on_start)
      @handler = handler
      @deadlines = Deadlines.new
      @metrics = handler.metrics
      @metrics.connections = -> { @deadlines.size }
    end

    def port = listeners.fetch(0).addr.fetch(1)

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

    # Waits for the first byte of a request, for at most the request timeout.
    def request_waiting?(socket)
      limit = Deadlines.now + request_timeout
      until socket.to_io.wait_readable(0.25)
        return false if @status != :Running || Deadlines.now >= limit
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

      response.keep_alive = false unless request.keep_alive? && @status == :Running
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
