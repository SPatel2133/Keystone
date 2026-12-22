require "minitest/autorun"
require "socket"
require_relative "../../lib/event_consumer/bundle"
require_relative "../../lib/shopify_ledger/admin"
require_relative "../support/shopify_fixture"

# Admin API connections are reused. These run against a server that keeps each
# connection open and does what the test says with each request on it.
class ShopifyAdminConnectionTest < Minitest::Test
  include ShopifyFixture

  EMPTY_ORDER = JSON.generate(data: { order: { id: ORDER, transactions: [],
                                               transactionsCount: { count: 0, precision: "EXACT" } } })

  def teardown
    @listener&.close
    @threads&.each(&:kill)&.each(&:join)
  end

  def reply(socket, status: "200 OK", body: EMPTY_ORDER, headers: "")
    socket.write("HTTP/1.1 #{status}\r\n#{headers}Content-Length: #{body.bytesize}\r\n\r\n#{body}")
  end

  # Calls the block with (socket, connection number, request number on it) for
  # every request. A block that returns :close ends that connection.
  def serve(&script)
    @listener = TCPServer.new("127.0.0.1", 0)
    @accepted = 0
    @threads = [Thread.new do
      loop do
        socket = @listener.accept
        number = (@accepted += 1)
        @threads << Thread.new { converse(socket, number, &script) }
      end
    rescue IOError
      nil # Closed by teardown.
    end]
  end

  def converse(socket, number)
    (1..).each do |request|
      length = 0
      line = nil
      while (line = socket.gets) && line != "\r\n"
        length = line.split.last.to_i if line.downcase.start_with?("content-length:")
      end
      break unless line

      socket.read(length)
      break if yield(socket, number, request) == :close
    end
  rescue IOError, SystemCallError
    nil
  ensure
    socket.close
  end

  def client(attempts: 1, **options)
    previous = ENV.fetch("SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK", nil)
    ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] = "1"
    endpoint = "http://127.0.0.1:#{@listener.addr[1]}#{PATH}"
    config = ShopifyLedger::Config.new({ "database" => "l.sqlite3", "secret" => "s", "api_attempts" => attempts,
                                         "api_read_timeout" => 0.5,
                                         "shops" => { ALPHA => { "token" => "t", "endpoint" => endpoint } } }, "/tmp")
    @slept = []
    ShopifyLedger::Admin.new(config, ALPHA, sleeper: ->(seconds) { @slept << seconds }, **options)
  ensure
    ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] = previous
  end

  def fetch(admin) = admin.order_transactions(ORDER)

  def test_later_requests_use_the_same_connection_even_from_other_threads
    serve { |socket| reply(socket) }
    admin = client
    fetch(admin)
    Thread.new { fetch(admin) }.join
    fetch(client)
    assert_equal 1, @accepted
  end

  def test_requests_in_flight_together_use_separate_connections
    arrived = Queue.new
    release = Queue.new
    serve do |socket|
      arrived << true
      release.pop
      reply(socket)
    end
    admin = client
    threads = Array.new(2) { Thread.new { fetch(admin) } }
    2.times { arrived.pop }
    2.times { release << true }
    threads.each(&:join)
    assert_equal 2, @accepted
  end

  # The server gives up on the connection just as the next request is sent on it.
  def test_a_connection_closed_while_idle_is_replaced_without_an_attempt_or_a_delay
    serve { |socket, _number, request| request == 1 ? reply(socket) : :close }
    admin = client(attempts: 1)
    3.times { assert_equal [], fetch(admin) }
    assert_equal 3, @accepted
    assert_empty @slept
  end

  def test_a_new_connection_that_closes_without_a_reply_is_a_failure
    serve { :close }
    error = assert_raises(ShopifyLedger::Admin::Transient) { fetch(client) }
    assert_match(/request failed/, error.message)
    assert_equal 1, @accepted
  end

  def test_a_reply_cut_off_partway_is_a_failure_and_the_connection_is_dropped
    serve do |socket, number, request|
      next reply(socket) unless number == 1 && request == 2

      socket.write("HTTP/1.1 200 OK\r\nContent-Length: 500\r\n\r\n{")
      :close
    end
    admin = client
    fetch(admin)
    assert_raises(ShopifyLedger::Admin::Transient) { fetch(admin) }
    assert_equal 1, @accepted, "the request must not be sent again after part of a reply"
    fetch(admin)
    assert_equal 2, @accepted
  end

  def test_no_connection_is_reused_after_an_error
    failures = {
      "server error" => ->(socket) { reply(socket, status: "503 Service Unavailable") },
      "too large" => ->(socket) { reply(socket, body: EMPTY_ORDER + (" " * 100_000)) },
      "read timeout" => ->(_socket) { sleep 2 }
    }
    failure = nil
    serve { |socket, _number, _request| failure ? failure.call(socket) : reply(socket) }
    admin = client(max_response_bytes: 10_000)
    failures.each do |name, broken|
      failure = nil
      fetch(admin)
      before = @accepted
      failure = broken
      assert_raises(ShopifyLedger::Admin::Transient, name) { fetch(admin) }
      failure = nil
      fetch(admin)
      assert_equal before + 1, @accepted, name
    end
  end

  def test_the_deadline_still_ends_a_dripped_reply_on_a_reused_connection
    serve do |socket, _number, request|
      next reply(socket) if request == 1

      socket.write("HTTP/1.1 200 OK\r\n")
      loop do
        sleep 0.1
        socket.write("X: 1\r\n")
      end
    end
    admin = client
    fetch(admin)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(ShopifyLedger::Admin::Transient) { fetch(admin) }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 40
    assert_equal 1, @accepted
  end
end
