require "minitest/autorun"
require "tmpdir"
require_relative "../../lib/event_consumer/bundle"
require_relative "../../lib/shopify_ledger/storage"
require_relative "../../lib/shopify_ledger/worker"

# Work per delivery must not grow with the number of deliveries ever received.
class ShopifyHistoryTest < Minitest::Test
  def setup
    @directory = Dir.mktmpdir
    @path = File.join(@directory, "ledger.sqlite3")
  end

  def teardown = FileUtils.remove_entry(@directory)

  def plan(db, statement, values) = db.execute("EXPLAIN QUERY PLAN #{statement}", values).map(&:last).join("; ")

  def test_worker_lookups_use_an_index_that_covers_the_order
    ShopifyLedger::Storage.new(@path).connect do |db|
      assert_includes plan(db, "SELECT MAX(id) FROM inbox WHERE shop = ? AND order_id = ?", %w[a o]),
                      "inbox_by_shop_order (shop=? AND order_id=?)"
      assert_includes plan(db, ShopifyLedger::Worker::NEXT_SHOP, ["a"]), "inbox_unfinished_by_shop (shop>?)"
    end
  end

  def test_an_existing_ledger_gains_the_indexes_without_a_schema_change
    storage = ShopifyLedger::Storage.new(@path)
    storage.connect do |db|
      ShopifyLedger::Storage::INDEXES.each_key { |name| db.execute("DROP INDEX #{name}") }
      db.execute("INSERT INTO inbox (shop, webhook_id, topic, order_id) VALUES ('a', 'w', 'orders/updated', 'o')")
      refute ShopifyLedger::Storage.current?(db)
    end
    storage.connect do |db|
      assert ShopifyLedger::Storage.current?(db)
      assert_equal 1, db.get_first_value("SELECT COUNT(*) FROM inbox")
    end
  end
end
