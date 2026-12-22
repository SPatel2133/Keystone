require "minitest/autorun"
require "socket"
require "timeout"
require "uri"
require_relative "../support/postgres_own_schema"
require_relative "../support/shopify_fixture"
require_relative "../../lib/shopify_ledger/postgres"

# PostgreSQL goes away for a moment and comes back, as it does when it restarts.
# Programs that were connected must carry on by themselves. A dropped connection
# is not enough to test this: while the server is down, reconnecting fails too.
class ShopifyPostgresOutageTest < Minitest::Test
  include ShopifyFixture

  URL = ENV["SHOPIFY_LEDGER_POSTGRES_URL"]

  # Passes connections on to PostgreSQL until it is shut, when it refuses them.
  class Gateway
    attr_reader :port

    def initialize(host, port)
      @target = [host, port]
      @port = 0
      open
    end

    def open
      @listener = TCPServer.new("127.0.0.1", @port)
      @port = @listener.addr[1]
      @sockets = Queue.new
      @accepting = Thread.new { loop { pass(@listener.accept) } }
      @accepting.report_on_exception = false
    end

    def shut
      @accepting.kill.join
      @listener.close
      @sockets.pop.close until @sockets.empty?
    end

    private

    def pass(client)
      server = TCPSocket.new(*@target)
      [client, server].each { |socket| @sockets << socket }
      { client => server, server => client }.each do |from, to|
        Thread.new do
          IO.copy_stream(from, to)
        rescue IOError, SystemCallError
          nil
        ensure
          [from, to].each(&:close)
        end
      end
    end
  end

  def setup
    skip "set SHOPIFY_LEDGER_POSTGRES_URL to run the PostgreSQL tests" unless URL
    @db = ShopifyLedger::Postgres::Database.new(URL)
    @db.execute("DROP TABLE IF EXISTS #{ShopifyLedger::Postgres::TABLES.join(", ")}")
    @db.migrate
    address = URI.parse(URL)
    @gateway = Gateway.new(address.host, address.port || 5432)
    # Changing a URI's host drops its password, so the text is changed instead.
    @url = URL.sub(%r{(?<=@)[^/?]+}, "127.0.0.1:#{@gateway.port}")
  end

  def teardown
    @gateway&.shut
    @db&.close
  end

  def through_the_gateway
    ShopifyFixture.run do |run|
      run.instance_variable_get(:@environment).merge!("SHOPIFY_LEDGER_INBOX" => "postgres", "SHOPIFY_LEDGER_POSTGRES_URL" => @url)
      yield run
    end
  end

  def eventually(seconds = 15)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until (result = yield)
      flunk "not within #{seconds} s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.1
    end
    assert result
  end

  def program(run, *command)
    input, output, errors, waiter = run.spawn(*command)
    drained = Thread.new { errors.read }
    yield output
  ensure
    begin
      Process.kill("KILL", waiter.pid) if waiter
    rescue Errno::ESRCH
      nil # It had already ended.
    end
    waiter&.join
    drained&.join
    [input, output, errors].compact.each(&:close)
  end

  def test_the_webhook_server_saves_again_once_the_database_is_back
    through_the_gateway do |run|
      run.with_endpoint do
        assert_equal 200, run.deliver("before")
        @gateway.shut
        # The first finds its connection gone, and the next cannot make another.
        assert_equal [503, 503, 503], Array.new(3) { |index| run.deliver("during-#{index}") }
        @gateway.open
        assert_equal 200, run.deliver("after")
        assert_equal 200, run.deliver("during-0")
      end
      assert_equal %w[after before during-0], @db.execute("SELECT webhook_id FROM inbox ORDER BY webhook_id").flatten
    end
  end

  def test_a_watching_worker_carries_on_once_the_database_is_back
    through_the_gateway do |run|
      run.admin.order([ShopifyFixture.transaction(SALE, "SALE", "12.00")])
      processed = -> { @db.get_first_value("SELECT COUNT(*) FROM inbox WHERE processed = 1") }
      receive = ->(id) { ShopifyLedger::Postgres.receive(@db, shop: ALPHA, webhook_id: id, topic: "orders/updated", order_id: ORDER) }
      receive.call("before")
      program(run, "bin/shopify-pg-worker", "--watch") do
        eventually { processed.call == 1 }
        @gateway.shut
        # It looks for work once a second, so it meets the outage at least twice.
        sleep 2.5
        receive.call("during")
        @gateway.open
        eventually { processed.call == 2 }
      end
    end
  end

  def test_the_exporter_reports_again_once_the_database_is_back
    through_the_gateway do |run|
      program(run, "bin/shopify-exporter") do |output|
        port = Integer(Timeout.timeout(30) { output.gets }.split.last)
        scrape = -> { Net::HTTP.start("127.0.0.1", port, nil, read_timeout: 15) { |http| http.get("/metrics").code } }
        assert_equal "200", scrape.call
        @gateway.shut
        assert_equal %w[503 503], Array.new(2) { scrape.call }
        @gateway.open
        assert_equal "200", scrape.call
      end
    end
  end
end
