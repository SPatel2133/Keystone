require "minitest/autorun"
require "timeout"
require_relative "../../lib/event_consumer/bundle"
require_relative "../../lib/shopify_ledger/config"
require_relative "../support/shopify_fixture"

class ShopifyWebhookRotationTest < Minitest::Test
  include ShopifyFixture

  BODY = JSON.generate(id: 101)

  def signature(secret) = [OpenSSL::HMAC.digest("SHA256", secret, BODY)].pack("m0")

  def test_old_secrets_are_accepted_counted_and_logged
    ShopifyFixture.run do |run|
      run.configure(secret: ["new-secret", "old-secret", "oldest-secret"])
      input, output, errors, waiter = run.spawn("bin/shopify-webhook")
      port = Integer(Timeout.timeout(30) { output.gets }.split.last)
      Net::HTTP.start("127.0.0.1", port, nil, read_timeout: 30, max_retries: 0) do |http|
        { "new-secret" => 200, "old-secret" => 200, "oldest-secret" => 200, "retired-secret" => 401 }.each do |secret, status|
          assert_equal status, run.deliver(secret, payload: BODY, signature: signature(secret), connection: http), secret
        end
        metrics = http.get("/metrics").body
        assert_includes metrics, %(shopify_webhook_old_secret_total{shop="#{ALPHA}"} 2\n)
      end
      Process.kill("TERM", waiter.pid)
      text = Timeout.timeout(30) { errors.read }
      waiter.value
      events = text.lines.map { |line| JSON.parse(line) }

      assert_equal [nil, true, true, nil], events.first(4).map { |event| event["old_secret"] }
      refute_match(/-secret"?[,}]/, text.gsub(/"webhook_id":"[^"]*"/, ""))
    ensure
      Process.kill("KILL", waiter.pid) if waiter&.alive?
      [input, output, errors].compact.each(&:close)
    end
  end

  def test_the_secret_may_be_a_string_or_a_list_of_up_to_three
    base = { "database" => "l.sqlite3", "shops" => { ALPHA => { "token" => "t" } } }
    secrets = ->(value) { ShopifyLedger::Config.new(base.merge("secret" => value), "/tmp").secrets }

    assert_equal ["one"], secrets.call("one")
    assert_equal %w[one two three], secrets.call(%w[one two three])
    [[], %w[1 2 3 4], ["ok", ""], ["ok", 5], nil].each do |value|
      assert_raises(ArgumentError, value.inspect) { secrets.call(value) }
    end
  end
end
