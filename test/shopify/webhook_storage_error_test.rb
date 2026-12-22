require "minitest/autorun"
require "timeout"
require "fileutils"
require_relative "../../lib/event_consumer/bundle"
require_relative "../support/shopify_fixture"

class ShopifyWebhookStorageErrorTest < Minitest::Test
  include ShopifyFixture

  BROKEN = {
    "not a database" => ->(path) { File.write(path, "not a database " * 100) },
    "another program's database" => ->(path) { SQLite3::Database.new(path) { |db| db.execute("CREATE TABLE inbox (x)") } },
    "a folder" => ->(path) { Dir.mkdir(path) },
    "read-only" => ->(path) { File.write(path, "").then { File.chmod(0o400, path) } }
  }.freeze

  def test_every_storage_failure_is_a_plain_retryable_503_and_is_logged
    BROKEN.each do |name, damage|
      ShopifyFixture.run do |run|
        damage.call(run.database)
        input, output, errors, waiter = run.spawn("bin/shopify-webhook")
        port = Integer(Timeout.timeout(30) { output.gets }.split.last)
        body = JSON.generate(id: 101)
        headers = { "X-Shopify-Hmac-Sha256" => [OpenSSL::HMAC.digest("SHA256", SECRET, body)].pack("m0"),
                    "X-Shopify-Shop-Domain" => ALPHA, "X-Shopify-Topic" => "orders/updated", "X-Shopify-Webhook-Id" => "one" }
        Net::HTTP.start("127.0.0.1", port, nil, read_timeout: 30, max_retries: 0) do |http|
          response = http.post("/webhooks", body, headers)
          assert_equal ["503", "1", '{"error":"storage_unavailable"}'], [response.code, response["retry-after"], response.body], name
          assert_equal "shopify-ledger", response["server"]
          assert_equal "503", http.get("/healthz").code, name

          FileUtils.chmod(0o600, run.database) if File.file?(run.database)
          FileUtils.rm_rf(run.database)
          assert_equal "200", http.post("/webhooks", body, headers).code, "#{name}, repaired"
          assert_equal "200", http.get("/healthz").code, "#{name}, repaired"
        end
        Process.kill("TERM", waiter.pid)
        failure = Timeout.timeout(30) { errors.read }.lines.map { |line| JSON.parse(line) }.first
        waiter.value

        assert_equal [503, "storage_unavailable", "one"], failure.values_at("status", "reason", "webhook_id"), name
        refute_empty failure.fetch("error"), name
      ensure
        Process.kill("KILL", waiter.pid) if waiter&.alive?
        [input, output, errors].compact.each(&:close)
      end
    end
  end
end
