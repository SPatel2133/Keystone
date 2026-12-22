require "minitest/autorun"
require "socket"
require_relative "../../lib/event_consumer/bundle"
require_relative "../../lib/shopify_ledger/config"
require_relative "../support/shopify_fixture"

class ShopifyWebhookLimitsTest < Minitest::Test
  include ShopifyFixture

  CAP = 200_000

  def serve(**settings)
    ShopifyFixture.run do |run|
      run.configure(**settings)
      run.with_endpoint do |process|
        connection = run.connection
        @port = connection.port
        connection.finish
        @sockets = []
        yield run, process
      ensure
        @sockets&.each(&:close)
      end
    end
  end

  def open_socket(bytes = "")
    socket = TCPSocket.new("127.0.0.1", @port)
    @sockets << socket
    socket.write(bytes)
    socket
  end

  # The status line the server sends, or nil if it closes without one.
  def status(socket, within: 30)
    assert socket.wait_readable(within), "no answer within #{within} s"
    socket.gets&.split&.fetch(1)&.to_i
  rescue Errno::ECONNRESET
    nil
  end

  # A webhook sent while other connections hold every slot.
  def deliver_patiently(run, id)
    connection = run.connection
    connection.read_timeout = 25
    run.deliver(id, connection: connection)
  ensure
    connection&.finish
  end

  def padded(bytes)
    empty = JSON.generate(id: 101, note: "")
    JSON.generate(id: 101, note: "x" * (bytes - empty.bytesize))
  end

  def head(extra, path: "/webhooks")
    "POST #{path} HTTP/1.1\r\nHost: localhost\r\n#{extra}\r\n"
  end

  def test_silent_connections_give_up_their_slots
    serve(request_timeout: 2) do |run|
      100.times { open_socket }
      assert_equal 200, deliver_patiently(run, "after-silence")
    end
  end

  def test_connections_that_trickle_headers_are_cut_off
    serve(request_timeout: 2) do |run|
      sockets = 100.times.map { open_socket("POST /webhooks HTTP/1.1\r\n") }
      trickle = Thread.new do
        loop do
          sleep 0.5
          sockets.each do |socket|
            socket.write("X-Slow: 1\r\n")
          rescue IOError, SystemCallError
            nil # Cut off by the server.
          end
        end
      end
      begin
        assert_equal 200, deliver_patiently(run, "during-trickle")
        assert_equal 408, status(sockets.first)
      ensure
        trickle.kill.join
      end
    end
  end

  def test_a_body_that_never_finishes_is_answered_408
    serve(request_timeout: 1) do |run|
      assert_equal 408, status(open_socket(head("Content-Length: 100\r\n") + "{"))
      assert_equal 408, status(open_socket(head("Transfer-Encoding: chunked\r\n") + "1\r\n{\r\n"))
      assert_equal 200, run.deliver("still-serving")
    end
  end

  def test_a_body_over_the_cap_is_refused_however_it_is_framed
    serve(max_body_bytes: CAP) do |run|
      assert_equal 200, run.deliver("at-the-cap", payload: padded(CAP))
      assert_equal 413, status(open_socket(head("Content-Length: #{CAP + 1}\r\n")))
      assert_equal 413, status(open_socket(head("Content-Length: 999999999999\r\n", path: "/elsewhere")))
      chunk = "x" * (CAP + 1)
      assert_equal 413, status(open_socket(head("Transfer-Encoding: chunked\r\n") + "#{chunk.bytesize.to_s(16)}\r\n#{chunk}\r\n"))
      assert_equal [["at-the-cap"]], run.read("SELECT webhook_id FROM inbox")
    end
  end

  def test_a_huge_chunked_body_is_not_kept_in_memory
    serve do |run, process|
      assert_equal 200, run.deliver("warm-up")
      before = resident_kilobytes(process.pid)
      socket = open_socket(head("Transfer-Encoding: chunked\r\n"))
      chunk = "x" * 1_000_000
      sent = 0
      begin
        60.times do
          socket.write("#{chunk.bytesize.to_s(16)}\r\n#{chunk}\r\n")
          sent += 1
        end
      rescue IOError, SystemCallError
        nil # The server stops reading at the cap and closes.
      end
      assert_operator sent, :<, 60, "the server took the whole body"
      assert_operator resident_kilobytes(process.pid) - before, :<, 60_000
      assert_equal 200, run.deliver("after-flood")
    end
  end

  def test_connections_over_the_limit_wait_for_a_free_one
    serve(max_connections: 2, request_timeout: 60) do |run|
      held = 2.times.map { open_socket }
      waiting = open_socket("GET /nothing HTTP/1.1\r\nHost: localhost\r\n\r\n")
      refute waiting.wait_readable(1), "a third connection was served beyond the limit"
      held.first.close
      assert_equal 404, status(waiting)
    end
  end

  def test_errors_do_not_name_the_server_or_its_internals
    serve do |_run|
      ["garbage\r\n\r\n", head("Content-Length: nope\r\n")].each do |bytes|
        socket = open_socket(bytes)
        assert socket.wait_readable(30)
        reply = socket.read
        assert_match(%r{\AHTTP/1.1 400 }, reply)
        refute_match(/webrick|ruby|<html/i, reply)
      end
    end
  end

  def test_limits_are_validated
    base = { "database" => "l.sqlite3", "secret" => "s", "shops" => { ALPHA => { "token" => "t" } } }
    { "request_timeout" => 0, "max_body_bytes" => 10, "max_connections" => 0 }.each do |key, value|
      error = assert_raises(ArgumentError) { ShopifyLedger::Config.new(base.merge(key => value), "/tmp") }
      assert_includes error.message, key
    end
    config = ShopifyLedger::Config.new(base, "/tmp")
    assert_equal [5, 5_242_880, 100], [config.request_timeout, config.max_body_bytes, config.max_connections]
  end

  private

  def resident_kilobytes(pid) = Integer(`ps -o rss= -p #{pid}`.strip)
end
