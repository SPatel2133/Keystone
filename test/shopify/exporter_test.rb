require "minitest/autorun"
require "timeout"
require_relative "../../lib/event_consumer/bundle"
require_relative "../support/shopify_scenarios"
require_relative "../../lib/shopify_ledger/exporter"

class ShopifyExporterTest < Minitest::Test
  include ShopifyFixture

  def export(run)
    input, output, errors, waiter = run.spawn("bin/shopify-exporter")
    port = Integer(Timeout.timeout(30) { output.gets }.split.last)
    yield port, waiter, errors
  ensure
    Process.kill("KILL", waiter.pid) if waiter&.alive?
    waiter&.join
    [input, output, errors].compact.each(&:close)
  end

  def fetch(port, path = "/metrics") = Net::HTTP.start("127.0.0.1", port, nil, read_timeout: 30) { |http| http.get(path) }

  def sample(response, line) = response.body.lines(chomp: true).grep(/\A#{Regexp.escape(line)} /).first&.split&.last

  def deliver_one(run)
    run.admin.order([ShopifyScenarios.sale])
    run.with_endpoint { assert_equal 200, run.deliver("sale") }
  end

  def test_each_scrape_reports_the_ledger_as_it_is_now
    ShopifyFixture.run do |run|
      deliver_one(run)
      export(run) do |port,|
        pending = %(shopify_ledger_deliveries{shop="#{ALPHA}",state="pending"})
        payments = %(shopify_ledger_transactions{shop="#{ALPHA}",source="delivery"})
        first = fetch(port)
        assert_equal "200", first.code
        assert_match(%r{\Atext/plain; version=0\.0\.4}, first["Content-Type"])
        assert_equal %w[1 0], [sample(first, pending), sample(first, payments)]
        run.worker
        assert_equal %w[0 1], [pending, payments].map { |line| sample(fetch(port), line) }
        refute_match(/12\.00|token|secret/, first.body)
      end
    end
  end

  def test_it_answers_only_a_read_of_its_one_page
    ShopifyFixture.run do |run|
      export(run) do |port,|
        assert_equal "404", fetch(port, "/webhooks").code
        refused = Net::HTTP.start("127.0.0.1", port, nil) { |http| http.post("/metrics", "x" * 100_000) }
        assert_equal ["405", "close"], [refused.code, refused["Connection"]&.downcase]
        assert_equal "200", fetch(port).code
      end
    end
  end

  def test_a_ledger_it_cannot_read_is_an_error_and_not_an_empty_report
    ShopifyFixture.run do |run|
      deliver_one(run)
      export(run) do |port,|
        File.rename(run.database, "#{run.database}.away")
        File.write(run.database, "not a database")
        broken = fetch(port)
        assert_equal ["503", '{"error":"ledger_unreadable"}'], [broken.code, broken.body]
        File.rename("#{run.database}.away", run.database)
        assert_equal "200", fetch(port).code
      end
    end
  end

  def test_sigterm_stops_it_cleanly
    ShopifyFixture.run do |run|
      export(run) do |port, waiter,|
        assert_equal "200", fetch(port).code
        Process.kill("TERM", waiter.pid)
        assert Timeout.timeout(15) { waiter.value }.success?
      end
    end
  end

  def test_servers_listen_only_on_this_machine_unless_told_otherwise
    handler = Struct.new(:metrics).new(ShopifyLedger::Metrics.new)
    limits = { port: 0, request_timeout: 1, max_connections: 1, shutdown_timeout: 1, stop_on: Queue.new, on_start: -> {} }
    { {} => "127.0.0.1", { address: "0.0.0.0" } => "0.0.0.0" }.each do |setting, expected|
      server = ShopifyLedger::Server.new(handler, **limits, **setting)
      assert_equal [expected], server.listeners.map { |listener| listener.addr.last }
    ensure
      server&.listeners&.each(&:close)
    end
  end

  def test_a_listen_address_that_is_not_an_address_is_refused
    ShopifyFixture.run do |run|
      run.instance_variable_get(:@environment)["SHOPIFY_LEDGER_BIND"] = "everywhere"
      stdout, stderr, status = run.command("bin/shopify-webhook")
      refute status.success?
      assert_empty stdout
      assert_match(/SHOPIFY_LEDGER_BIND must be an IP address/, stderr)
    end
  end
end
