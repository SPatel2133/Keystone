require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../../lib/event_consumer/bundle"
require_relative "../../lib/shopify_ledger/storage"

# Writers queue on a lock file beside the ledger. Most tests give SQLite no busy
# timeout at all, so a writer that did not wait for its turn fails at once.
class ShopifyTurnstileTest < Minitest::Test
  STORAGE = File.expand_path("../../lib/shopify_ledger/storage", __dir__)
  BUNDLE = File.expand_path("../../lib/event_consumer/bundle", __dir__)
  WRITERS = 4
  WRITES = 25

  # Opens first, then says "ready" and waits for a line before writing.
  CONTENDER = <<~RUBY.freeze
    ShopifyLedger::Storage.new(ARGV[0], busy_timeout: 0).connect do |db|
      puts "ready"
      $stdout.flush
      $stdin.gets
      Integer(ARGV[1]).times do |index|
        ShopifyLedger::Storage.transaction(db) do
          db.execute("INSERT INTO checkpoints (shop, synced_through) VALUES (?, 'x')", ["\#{Process.pid}-\#{index}"])
          sleep 0.001
        end
      end
    end
  RUBY

  HOLDER = <<~RUBY.freeze
    ShopifyLedger::Storage.new(ARGV[0]).connect do |db|
      ShopifyLedger::Storage.transaction(db) do
        puts "held"
        $stdout.flush
        sleep
      end
    end
  RUBY

  def setup
    @directory = Dir.mktmpdir("shopify-turnstile")
    @path = File.join(@directory, "ledger.sqlite3")
    @lock = "#{@path}.turn"
    ShopifyLedger::Storage.new(@path).connect { nil }
    @children = []
  end

  def teardown
    @children.each do |child|
      Process.kill("KILL", child.pid)
    rescue Errno::ESRCH
      nil
    end
    @children.each(&:join)
    File.chmod(0o755, @directory)
    FileUtils.remove_entry(@directory)
  end

  def child(script, *arguments)
    stdin, stdout, waiter = Open3.popen2(RbConfig.ruby, "-r#{BUNDLE}", "-r#{STORAGE}", "-e", script, @path, *arguments)
    @children << waiter
    [stdin, stdout, waiter]
  end

  def holder
    _stdin, stdout, waiter = child(HOLDER)
    assert_equal "held\n", stdout.gets
    waiter
  end

  def write(db, key)
    ShopifyLedger::Storage.transaction(db) do
      db.execute("INSERT INTO checkpoints (shop, synced_through) VALUES (?, 'x')", [key])
    end
  end

  def connect(busy_timeout: 0, &block)
    ShopifyLedger::Storage.new(@path, busy_timeout: busy_timeout).connect(&block)
  end

  def count = connect(busy_timeout: 1000) { |db| db.get_first_value("SELECT COUNT(*) FROM checkpoints") }
  def seconds = (started = now; yield; now - started)
  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  def test_threads_and_processes_take_turns
    processes = Array.new(WRITERS) { child(CONTENDER, WRITES.to_s) }
    processes.each { |_, stdout, _| assert_equal "ready\n", stdout.gets }
    connections = Array.new(WRITERS) { ShopifyLedger::Storage.new(@path, busy_timeout: 0).open }
    processes.each { |stdin, _, _| stdin.puts }
    threads = connections.each_with_index.map do |db, writer|
      Thread.new do
        WRITES.times do |index|
          ShopifyLedger::Storage.transaction(db) do
            db.execute("INSERT INTO checkpoints (shop, synced_through) VALUES (?, 'x')", ["thread-#{writer}-#{index}"])
            sleep 0.001
          end
        end
      end
    end
    threads.each(&:join)
    assert processes.all? { |_, _, waiter| waiter.value.success? }, "a writer process was refused"
    connections.each(&:close)
    assert_equal 2 * WRITERS * WRITES, count
  end

  def test_a_killed_holder_does_not_block_the_writer_waiting_behind_it
    held = holder
    connect do |db|
      waiting = Thread.new { write(db, "after") }
      sleep 0.1
      Process.kill("KILL", held.pid)
      waiting.join
    end
    assert_equal 1, count
  end

  # One slow moment must not take a process out of the queue for good, or it
  # would lose to every writer that is still in line.
  def test_after_a_slow_holder_writers_line_up_again
    turnstile = ShopifyLedger::Storage::Turnstile
    held = holder
    connect(busy_timeout: 0) { |db| assert_raises(SQLite3::BusyException) { write(db, "gives up waiting") } }
    sleep turnstile::SKIP + 0.2
    waited = nil
    waiting = Thread.new do
      connect(busy_timeout: 0) { |db| waited = seconds { write(db, "waits in line") } }
    end
    sleep 0.3
    Process.kill("KILL", held.pid)
    waiting.join
    assert_operator waited, :>=, 0.2, "it blocked on the queue instead of going straight to a locked database"
    assert_equal 1, count
  end

  def test_a_frozen_holder_delays_writers_only_briefly_and_only_once
    held = holder
    Process.kill("STOP", held.pid)
    connect(busy_timeout: 250) do |db|
      first = seconds { assert_raises(SQLite3::BusyException) { write(db, "first") } }
      assert_operator first, :>=, ShopifyLedger::Storage::Turnstile::LIMIT
      assert_operator first, :<, 10
      second = seconds { assert_raises(SQLite3::BusyException) { write(db, "second") } }
      assert_operator second, :<, ShopifyLedger::Storage::Turnstile::LIMIT
      Process.kill("KILL", held.pid)
      held.join
      write(db, "third")
    end
    assert_equal 1, count
  end

  def test_the_lock_file_is_as_accessible_as_the_ledger_whatever_the_umask
    File.delete(@lock)
    File.chmod(0o660, @path)
    saved = File.umask(0o077)
    begin
      connect { |db| write(db, "one") }
    ensure
      File.umask(saved)
    end
    assert_equal 0o660, File.stat(@lock).mode & 0o777
  end

  def test_a_user_who_can_only_read_the_lock_file_still_takes_turns
    File.chmod(0o444, @lock)
    held = holder
    Process.kill("STOP", held.pid)
    connect do |db|
      assert_operator seconds { assert_raises(SQLite3::BusyException) { write(db, "one") } },
                      :>=, ShopifyLedger::Storage::Turnstile::LIMIT
    end
  end

  def test_writes_go_on_when_the_lock_file_cannot_be_opened
    File.chmod(0o000, @lock)
    skip "running with permission to read any file" if File.readable?(@lock)

    _out, err = capture_io { connect { |db| 2.times { |index| write(db, "w#{index}") } } }
    assert_equal 2, count
    assert_equal 1, err.scan("ledger_turnstile_unavailable").size
  end

  def test_writes_go_on_when_the_lock_file_cannot_be_created
    connect do |db|
      write(db, "one") # Leaves the write-ahead log in place for a folder that turns read-only.
      File.delete(@lock)
      File.chmod(0o555, @directory)
      skip "running with permission to write any folder" if File.writable?(@directory)

      capture_io { write(db, "two") }
      refute_path_exists @lock
      File.chmod(0o755, @directory)
    end
    assert_equal 2, count
  end
end
