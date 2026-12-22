require "minitest/autorun"
require "tmpdir"
require_relative "../../lib/event_consumer/bundle"
require_relative "../../lib/shopify_ledger/inbox"
require_relative "../../lib/shopify_ledger/move_shop"
require_relative "../../lib/shopify_ledger/worker"
require_relative "../support/shopify_scenarios"

# Simulates losing power. Everything flushed survives; the write-ahead log can
# end at any later byte, with garbage after it. Cutting the log at every frame
# boundary and inside every frame must always recover the ledger exactly as it
# was after some commit, and never without a delivery already acknowledged.
class ShopifyPowerLossTest < Minitest::Test
  include ShopifyFixture

  ORDERS = Integer(ENV.fetch("SHOPIFY_POWER_LOSS_ORDERS", "12"))
  LOG_HEADER = 32
  FRAME = 24 + 4096

  def state(db)
    [db.execute("SELECT webhook_id, processed FROM inbox ORDER BY id"),
     db.execute("SELECT transaction_id, amount FROM transactions ORDER BY transaction_id"),
     db.execute("SELECT transaction_id, status FROM payment_events ORDER BY transaction_id")]
  end

  # Runs webhooks and worker steps, noting the flushed log size after each.
  def history(run)
    config_path = run.instance_variable_get(:@config_path)
    config = ShopifyLedger::Config.read(config_path)
    storage = ShopifyLedger::Storage.new(run.database)
    observer = storage.open
    observer.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    original = File.binread(run.database)
    log = "#{run.database}-wal"
    inbox = ShopifyLedger::Inbox.new(storage, keep_open: true)
    worker = ShopifyLedger::Worker.new(config)
    points = [[0, state(observer)]]
    note = -> { points << [File.size(log), state(observer)] }
    ORDERS.times do |index|
      gid = "gid://shopify/Order/#{1000 + index}"
      run.admin.order([ShopifyFixture.transaction("gid://shopify/OrderTransaction/#{index + 1}", "SALE", "#{index}.25")], id: gid)
      assert inbox.receive(shop: ALPHA, webhook_id: "w#{index}", topic: "orders/updated", order_id: gid)
      note.call
      next unless index.odd?

      assert_equal "processed", worker.run_once
      note.call
    end
    assert_equal original, File.binread(run.database), "every change is still in the log"
    [original, File.binread(log), points]
  ensure
    observer&.close
  end

  def test_every_cut_of_the_log_recovers_a_committed_state_with_all_acknowledged_deliveries
    saved = ENV.fetch("SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK", nil)
    ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] = "1"
    ShopifyFixture.run do |run|
      original, log, points = history(run)
      random = Random.new(1)
      frames = (log.bytesize - LOG_HEADER) / FRAME
      cuts = (0..frames).flat_map do |frame|
        boundary = LOG_HEADER + (frame * FRAME)
        [[boundary, false], [boundary + random.rand(1...FRAME), false], [boundary + random.rand(1...FRAME), true]]
      end
      cuts = cuts.select { |offset, _| offset <= log.bytesize } + [[0, false], [random.rand(1...LOG_HEADER), false]]
      Dir.mktmpdir do |directory|
        path = File.join(directory, "after.sqlite3")
        cuts.each do |offset, garbage|
          FileUtils.rm_f(["#{path}-wal", "#{path}-shm"])
          File.binwrite(path, original)
          tail = garbage ? random.bytes(FRAME) : ""
          File.binwrite("#{path}-wal", log.byteslice(0, offset) + tail)
          expected = points.reverse.find { |flushed, _| flushed <= offset }.last
          SQLite3::Database.new(path) do |db|
            db.execute("PRAGMA synchronous = OFF")
            assert_equal expected, state(db), "log cut at byte #{offset} of #{log.bytesize}"
            assert_equal "ok", db.get_first_value("PRAGMA integrity_check")
          end
        end
      end
      assert_operator cuts.size, :>, 100
      puts "power loss: #{cuts.size} cuts, #{points.size - 1} acknowledged steps" if ENV["SHOPIFY_POWER_LOSS_ORDERS"]
    end
  ensure
    saved ? ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] = saved : ENV.delete("SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK")
  end

  # Without this the simulation above would not describe the real process. It
  # runs in a clean process because the suite skips the drive-cache flush.
  def test_every_ledger_connection_flushes_each_commit
    script = <<~RUBY
      require_relative #{File.expand_path("../../lib/event_consumer/bundle", __dir__).inspect}
      require_relative #{File.expand_path("../../lib/shopify_ledger/move_shop", __dir__).inspect}
      settings = lambda do |db, schema = "main"|
        ["\#{schema}.journal_mode", "\#{schema}.synchronous", "fullfsync", "checkpoint_fullfsync"].map { |name| db.get_first_value("PRAGMA \#{name}") }
      end
      path, other = ARGV
      # The second open is of a file already in log mode, which must not fall back to the unflushed default.
      2.times { ShopifyLedger::Storage.new(path).connect { |db| p settings.call(db) } }
      ShopifyLedger::Storage.new(other).connect { nil }
      ShopifyLedger::MoveShop.attached(path, other) { |db| p settings.call(db, "other") }
    RUBY
    Dir.mktmpdir do |directory|
      program = File.join(directory, "settings.rb")
      File.write(program, script)
      stdout, stderr, status = Open3.capture3(CrashHarness::CLEAN_ENV.merge("RUBYLIB" => nil), RbConfig.ruby, program,
                                              File.join(directory, "ledger.sqlite3"), File.join(directory, "eu.sqlite3"))
      assert status.success?, stderr
      assert_equal [%(["wal", 2, 1, 1])] * 3, stdout.lines(chomp: true)
    end
  end

  def test_the_open_inbox_follows_a_restored_file
    Dir.mktmpdir do |directory|
      path = File.join(directory, "ledger.sqlite3")
      storage = ShopifyLedger::Storage.new(path)
      inbox = ShopifyLedger::Inbox.new(storage, keep_open: true)
      receive = ->(id) { inbox.receive(shop: "a", webhook_id: id, topic: "orders/updated", order_id: "o") }
      receive.call("before")
      restored = File.join(directory, "restored.sqlite3")
      ShopifyLedger::Storage.new(restored).connect { nil }
      FileUtils.rm_f(["#{path}-wal", "#{path}-shm"])
      File.rename(restored, path)
      receive.call("after")
      stored = storage.connect { |db| db.execute("SELECT webhook_id FROM inbox").flatten }
      assert_equal ["after"], stored, "the delivery went to the file now in place"
    end
  end
end
