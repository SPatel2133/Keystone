require "minitest/autorun"
require "timeout"
require_relative "../../lib/event_consumer/bundle"
require_relative "../support/shopify_fixture"

class ShopifyWebhookObservabilityTest < Minitest::Test
  include ShopifyFixture

  # The server with its stderr in hand, which the fixture does not give out.
  class Served
    attr_reader :lines

    def initialize(run)
      @input, @output, @errors, @waiter = run.spawn("bin/shopify-webhook")
      @port = Integer(Timeout.timeout(30) { @output.gets }.split.last)
    end

    def connection = Net::HTTP.start("127.0.0.1", @port, nil, read_timeout: 30, max_retries: 0)

    def get(path)
      http = connection
      http.get(path)
    ensure
      http&.finish
    end

    # Stops the server and returns everything it logged, parsed.
    def log
      Process.kill("TERM", @waiter.pid)
      text = Timeout.timeout(30) { @errors.read }
      @waiter.value
      [text, text.lines.map { |line| JSON.parse(line) }]
    end

    def close
      Process.kill("KILL", @waiter.pid) if @waiter.alive?
      [@input, @output, @errors].each(&:close)
      @waiter.join
    end
  end

  def serve(**settings)
    ShopifyFixture.run do |run|
      run.configure(**settings)
      server = Served.new(run)
      yield run, server
    ensure
      server&.close
    end
  end

  def deliver(run, server, id, **options)
    connection = server.connection
    run.deliver(id, connection: connection, **options)
  ensure
    connection&.finish
  end

  def sample(metrics, line) = metrics.lines.map(&:chomp).grep(/\A#{Regexp.escape(line)} /).first&.split&.last

  def test_every_response_is_logged_once_without_bodies_signatures_or_secrets
    serve do |run, server|
      body = JSON.generate(id: 101, note: "private-note")
      assert_equal 200, deliver(run, server, "first", payload: body)
      assert_equal 200, deliver(run, server, "first", payload: body)
      assert_equal 401, deliver(run, server, "forged", signature: "c2lnbmF0dXJl")
      assert_equal 403, deliver(run, server, "stranger", shop: "intruder.myshopify.com")
      assert_equal "404", server.get("/nowhere?token=abc").code
      text, logged = server.log
      events = logged.select { |event| event["event"] == "webhook_response" }

      assert_equal [[200, "stored", ALPHA, "first"], [200, "duplicate", ALPHA, "first"],
                    [401, "invalid_signature", ALPHA, "forged"], [403, "unconfigured_shop", nil, "stranger"],
                    [404, "not_found", nil, nil]],
                   events.map { |event| event.values_at("status", "reason", "shop", "webhook_id") }
      assert(events.all? { |event| event["event"] == "webhook_response" && event["ms"].is_a?(Numeric) })
      [SECRET, "private-note", "c2lnbmF0dXJl", "intruder", "token=abc"].each { |secret| refute_includes text, secret }
    end
  end

  def test_metrics_count_responses_times_and_groups_without_attacker_labels
    serve do |run, server|
      assert_equal 200, deliver(run, server, "one")
      assert_equal 200, deliver(run, server, "two")
      5.times { |number| assert_equal 403, deliver(run, server, "x#{number}", shop: "made-up-#{number}.myshopify.com") }
      response = server.get("/metrics")
      metrics = response.body

      assert_equal "200", response.code
      assert_match(/\Atext\/plain/, response["content-type"])
      assert_equal "2", sample(metrics, %(shopify_webhook_responses_total{route="webhooks",status="200",reason="stored",shop="#{ALPHA}"}))
      assert_equal "5", sample(metrics, %(shopify_webhook_responses_total{route="webhooks",status="403",reason="unconfigured_shop",shop=""}))
      refute_includes metrics, "made-up"
      assert_equal "7", sample(metrics, "shopify_webhook_acknowledgment_seconds_count")
      assert_equal "2", sample(metrics, "shopify_webhook_group_size_count")
      assert_equal "1", sample(metrics, "shopify_webhook_requests_in_progress")
    end
  end

  def test_healthz_follows_the_ledger
    serve do |run, server|
      assert_equal "200", server.get("/healthz").code, "a ledger not yet created is usable"
      assert_equal 200, deliver(run, server, "create")
      assert_equal "200", server.get("/healthz").code
      File.chmod(0o400, run.database)
      begin
        response = server.get("/healthz")
        assert_equal ["503", "5", '{"error":"ledger_unusable"}'], [response.code, response["retry-after"], response.body]
      ensure
        File.chmod(0o600, run.database)
      end
      assert_equal "405", post(server, "/healthz")
    end
  end

  def test_healthz_reports_a_file_that_is_not_a_ledger
    serve do |run, server|
      File.write(run.database, "not a database " * 100)
      assert_equal "503", server.get("/healthz").code
    end
  end

  def test_an_unread_stderr_does_not_stop_the_server
    serve do |run, server|
      connection = server.connection
      # Far more log than a pipe holds, with nobody reading it.
      Timeout.timeout(120) do
        1500.times { |number| assert_equal 200, run.deliver("quiet-#{number}", connection: connection) }
      end
      connection.finish
    end
  end

  private

  def post(server, path)
    http = server.connection
    http.post(path, "", "Content-Type" => "text/plain").code
  ensure
    http&.finish
  end
end
