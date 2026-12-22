require "minitest/autorun"
require "tmpdir"
require_relative "../support/shopify_fixture"
require_relative "../../lib/shopify_ledger/inbox"

class GroupCommitTest < Minitest::Test
  # Counts transactions and can hold the first one open so a group forms behind it.
  class ObservedStorage < ShopifyLedger::Storage
    attr_reader :connections
    attr_accessor :gate, :failure

    def connect
      @connections = (@connections || 0) + 1
      gate&.pop if @connections == 1
      raise failure if failure && @connections > 1

      super
    end
  end

  def setup
    @directory = Dir.mktmpdir
    @path = File.join(@directory, "shopify.sqlite3")
    @storage = ObservedStorage.new(@path)
    @storage.gate = Queue.new
    @inbox = ShopifyLedger::Inbox.new(@storage)
  end

  def teardown = FileUtils.remove_entry(@directory)

  def receive(id, order: "gid://shopify/Order/1", **options)
    @inbox.receive(shop: "a", webhook_id: id, topic: "orders/updated", order_id: order, **options)
  end

  # Starts one blocked commit, queues the calls behind it, then releases it.
  def grouped(*calls)
    first = Thread.new { receive("first") }
    wait_until { @storage.connections == 1 }
    threads = calls.map do |call|
      Thread.new { call.call }.tap { |thread| thread.report_on_exception = false }
    end
    wait_until { @inbox.instance_variable_get(:@pending).size == calls.size }
    @storage.gate << true
    first.join(5) or flunk "first commit did not finish"
    threads.map do |thread|
      thread.join(5) or flunk "grouped request did not finish"
      thread.value
    rescue StandardError => error
      error
    end
  end

  def wait_until
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    until yield
      flunk "condition not reached" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.001
    end
  end

  def stored = SQLite3::Database.new(@path) { |db| return db.execute("SELECT webhook_id FROM inbox ORDER BY id").flatten }

  def test_waiting_deliveries_share_one_transaction
    results = grouped(*Array.new(20) { |index| -> { receive("d#{index}") } })
    assert_equal [true] * 20, results
    assert_equal 2, @storage.connections
    assert_equal 21, stored.size
  end

  def test_the_size_of_each_stored_group_is_reported
    sizes = []
    @inbox = ShopifyLedger::Inbox.new(@storage, on_group: ->(size) { sizes << size })
    grouped(*Array.new(20) { |index| -> { receive("d#{index}") } })
    assert_equal [1, 20], sizes
  end

  def test_duplicate_in_one_group_is_stored_and_notified_once
    notified = Queue.new
    results = grouped(*Array.new(5) { -> { receive("same", after_commit: -> { notified << 1 }) } })
    assert_equal 1, results.count(true)
    assert_equal 4, results.count(false)
    assert_equal 1, notified.size
    assert_equal %w[first same], stored
  end

  def test_conflict_fails_only_its_own_request
    results = grouped(-> { receive("first", order: "gid://shopify/Order/2") }, -> { receive("good") })
    assert_instance_of ShopifyLedger::Inbox::IdentityConflict, results[0]
    assert_equal true, results[1]
    assert_equal %w[first good], stored
  end

  def test_failed_commit_is_reported_to_every_waiter_and_the_inbox_recovers
    @storage.failure = SQLite3::BusyException.new("locked")
    results = grouped(-> { receive("x") }, -> { receive("y") })
    assert_equal [SQLite3::BusyException] * 2, results.map(&:class)
    assert_equal %w[first], stored
    @storage.failure = nil
    assert_equal true, receive("x")
  end

  def test_groups_larger_than_the_limit_are_split
    count = ShopifyLedger::Inbox::MAX_BATCH + 10
    results = grouped(*Array.new(count) { |index| -> { receive("d#{index}") } })
    assert_equal count, results.count(true)
    assert_equal 3, @storage.connections
  end
end
