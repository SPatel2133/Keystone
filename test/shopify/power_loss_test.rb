require "minitest/autorun"
require "tmpdir"
require_relative "../../lib/event_consumer/bundle"
require_relative "../../lib/shopify_ledger/move_shop"
require_relative "../support/power_loss"
require_relative "../support/shopify_scenarios"

# Cutting the log at every frame boundary and inside every frame must always
# recover the ledger exactly as it was after some commit, and never without a
# delivery that was already acknowledged.
class ShopifyPowerLossTest < Minitest::Test
  include ShopifyFixture

  ORDERS = Integer(ENV.fetch("SHOPIFY_POWER_LOSS_ORDERS", "12"))

  def test_every_cut_of_the_log_recovers_a_committed_state_with_all_acknowledged_deliveries
    saved = ENV.fetch("SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK", nil)
    ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] = "1"
    ShopifyFixture.run do |run|
      recording = PowerLoss.record(run, orders: ORDERS)
      cuts = recording.cuts
      Dir.mktmpdir do |directory|
        cuts.each do |offset, garbage|
          state, integrity = recording.recover(directory, offset, garbage)
          assert_equal recording.expected(offset).state, state, "log cut at byte #{offset} of #{recording.log.bytesize}"
          assert_equal "ok", integrity
        end
      end
      assert_operator cuts.size, :>, 100
      puts "power loss: #{cuts.size} cuts, #{recording.points.size - 1} acknowledged steps" if ENV["SHOPIFY_POWER_LOSS_ORDERS"]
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
    ensure
      inbox&.close
    end
  end
end
