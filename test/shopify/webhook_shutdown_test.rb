require "minitest/autorun"
require "socket"
require "timeout"
require_relative "../../lib/event_consumer/bundle"
require_relative "../support/shopify_fixture"

class ShopifyWebhookShutdownTest < Minitest::Test
  include ShopifyFixture

  # A server process with its pipes, so a test can signal it and see it exit.
  def serve(command = nil, **settings)
    ShopifyFixture.run do |run|
      run.configure(**settings)
      environment = run.instance_variable_get(:@environment)
      command ||= [File.join(ShopifyFixture::ROOT, "bin/shopify-webhook")]
      input, output, errors, process = Open3.popen3(environment, *command)
      @port = Integer(Timeout.timeout(30) { output.gets }.split.last)
      drain = Thread.new { errors.read }
      @sockets = []
      yield run, process, drain
    ensure
      @sockets&.each(&:close)
      if process&.alive?
        Process.kill("KILL", process.pid)
        process.join
      end
      drain&.join
      [input, output, errors].compact.each(&:close)
    end
  end

  def request(id)
    body = JSON.generate(id: 101)
    signature = [OpenSSL::HMAC.digest("SHA256", SECRET, body)].pack("m0")
    "POST /webhooks HTTP/1.1\r\nHost: localhost\r\nContent-Length: #{body.bytesize}\r\n" \
      "X-Shopify-Hmac-Sha256: #{signature}\r\nX-Shopify-Shop-Domain: #{ALPHA}\r\n" \
      "X-Shopify-Topic: orders/updated\r\nX-Shopify-Webhook-Id: #{id}\r\n\r\n#{body}"
  end

  def connect(bytes = "")
    socket = TCPSocket.new("127.0.0.1", @port)
    @sockets << socket
    socket.write(bytes)
    socket
  end

  def status(socket)
    assert socket.wait_readable(30), "no answer"
    socket.gets&.split&.fetch(1)&.to_i
  rescue Errno::ECONNRESET
    nil
  end

  def wait_for_connections(count)
    Timeout.timeout(30) do
      # The request for the metrics is one of the connections.
      sleep 0.05 until Net::HTTP.get(URI("http://127.0.0.1:#{@port}/metrics"))[/^shopify_webhook_connections (\d+)/, 1].to_i == count + 1
    end
  end

  def exit_status(process)
    assert process.join(30), "the server did not exit"
    process.value
  end

  def test_requests_already_received_are_answered_and_stored
    %w[TERM INT].each do |signal|
      serve do |run, process, _log|
        accepted = 5.times.map { connect }
        wait_for_connections(5)
        # While the server is frozen, requests arrive on connections it holds
        # and on new ones it has not yet taken, and then it is told to stop.
        Process.kill("STOP", process.pid)
        accepted.each_with_index { |socket, number| socket.write(request("held-#{number}")) }
        waiting = 5.times.map { |number| connect(request("waiting-#{number}")) }
        Process.kill(signal, process.pid)
        Process.kill("CONT", process.pid)

        assert_equal [200] * 10, (accepted + waiting).map { |socket| status(socket) }, signal
        assert exit_status(process).success?
        assert_equal 10, run.read("SELECT COUNT(*) FROM inbox").flatten.first
        assert_raises(Errno::ECONNREFUSED) { TCPSocket.new("127.0.0.1", @port) }
      end
    end
  end

  def test_stuck_clients_are_told_and_do_not_hold_up_the_exit
    serve(request_timeout: 60, shutdown_timeout: 5) do |_run, process, log|
      half_headers = connect("POST /webhooks HTTP/1.1\r\nHost: localhost\r\n")
      half_body = connect(request("half")[0..-4])
      idle = connect
      wait_for_connections(3)
      Process.kill("TERM", process.pid)

      assert_equal [408, 408, nil], [half_headers, half_body, idle].map { |socket| status(socket) }
      assert exit_status(process).success?
      refute_includes log.value, "server_stop_forced"
    end
  end

  def test_a_request_waiting_for_a_connection_slot_is_still_answered
    serve(max_connections: 2, request_timeout: 60, shutdown_timeout: 5) do |run, process, _log|
      2.times { connect("POST /webhooks HTTP/1.1\r\n") }
      waiting = connect(request("queued"))
      refute waiting.wait_readable(1), "served beyond the limit"
      Process.kill("TERM", process.pid)

      assert_equal 200, status(waiting)
      assert exit_status(process).success?
      assert_equal [["queued"]], run.read("SELECT webhook_id FROM inbox")
    end
  end

  def test_the_exit_is_forced_when_a_request_cannot_finish
    Dir.mktmpdir do |directory|
      script = File.join(directory, "stuck-webhook")
      File.write(script, <<~RUBY)
        require #{File.join(ShopifyFixture::ROOT, "lib/event_consumer/bundle").inspect}
        require #{File.join(ShopifyFixture::ROOT, "lib/shopify_ledger/webhook").inspect}
        ShopifyLedger::Webhook.run(after_commit: -> { sleep })
      RUBY
      serve([RbConfig.ruby, script], shutdown_timeout: 2) do |run, process, log|
        connect(request("stuck"))
        Timeout.timeout(30) do
          sleep 0.05 until File.exist?(run.database) && run.read("SELECT COUNT(*) FROM inbox").flatten.first == 1
        end
        Process.kill("TERM", process.pid)

        assert_equal 1, exit_status(process).exitstatus
        assert_includes log.value, "server_stop_forced"
      end
    end
  end
end
