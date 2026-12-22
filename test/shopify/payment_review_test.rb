require "minitest/autorun"
require "tmpdir"
require_relative "../../lib/event_consumer/bundle"
require_relative "../../lib/shopify_ledger/payments"
require_relative "../../lib/shopify_ledger/storage"

# The review reads only the orders that have a refund. Each case runs on SQLite,
# and again on PostgreSQL below.
module PaymentReviewCases
  SHOP = "alpha.myshopify.com".freeze
  OTHER = "beta.myshopify.com".freeze

  # Counts the rows each statement hands back.
  class Counting
    attr_reader :loaded

    def initialize(db)
      @db = db
      @loaded = 0
    end

    def execute(*arguments)
      rows = @db.execute(*arguments)
      @loaded += rows.size
      rows.each { |row| yield row } if block_given?
      rows
    end

    def get_first_value(*arguments) = @db.get_first_value(*arguments)
  end

  def pay(shop, order, kind, amount, currency = "CAD")
    @number = @number.to_i + 1
    @db.execute("INSERT INTO transactions (shop, transaction_id, order_id, currency, kind, amount) VALUES (?, ?, ?, ?, ?, ?)",
                [shop, "t#{@number}", order, currency, kind, amount])
  end

  def over(order, collected, refunded, currency = "CAD")
    { order_id: order, currency: currency, collected: collected, refunded: refunded }
  end

  def arrange
    50.times { |index| pay(SHOP, "paid-#{index}", "SALE", "10.00") }
    pay(SHOP, "over", "SALE", "10.00")
    pay(SHOP, "over", "REFUND", "12.00")
    pay(SHOP, "within", "SALE", "10.00")
    pay(SHOP, "within", "REFUND", "10.00")
    pay(SHOP, "split", "CAPTURE", "5.00")
    pay(SHOP, "split", "REFUND", "1.00", "USD")
    pay(SHOP, "refund-only", "REFUND", "2.00")
    # The same order name at another shop, refunded there and not here.
    pay(OTHER, "paid-0", "REFUND", "99.00")
  end

  def test_refunds_beyond_collections_are_found_without_loading_the_other_orders
    arrange
    db = Counting.new(@db)
    review = ShopifyLedger::Payments.review(db, SHOP)
    assert_equal [over("over", "10.00", "12.00"), over("refund-only", "0.00", "2.00"), over("split", "0.00", "1.00", "USD")],
                 review[:refunds_exceeding_collected]
    assert_equal 7, db.loaded
  end

  def test_one_order_is_reviewed_alone
    arrange
    assert_equal [over("over", "10.00", "12.00")],
                 ShopifyLedger::Payments.review(@db, SHOP, order_id: "over")[:refunds_exceeding_collected]
    assert_empty ShopifyLedger::Payments.review(@db, SHOP, order_id: "paid-0")[:refunds_exceeding_collected]
    assert_equal [over("paid-0", "0.00", "99.00")],
                 ShopifyLedger::Payments.review(@db, OTHER)[:refunds_exceeding_collected]
  end
end

class ShopifyPaymentReviewTest < Minitest::Test
  include PaymentReviewCases

  def setup
    @directory = Dir.mktmpdir("shopify-review")
    @db = ShopifyLedger::Storage.new(File.join(@directory, "ledger.sqlite3")).open
  end

  def teardown
    @db&.close
    FileUtils.remove_entry(@directory)
  end
end

class ShopifyPostgresPaymentReviewTest < Minitest::Test
  include PaymentReviewCases

  URL = ENV["SHOPIFY_LEDGER_POSTGRES_URL"]

  # A schema of its own, since test files run at the same time.
  def setup
    skip "set SHOPIFY_LEDGER_POSTGRES_URL to run the PostgreSQL tests" unless URL
    require_relative "../../lib/shopify_ledger/postgres"
    @schema = ShopifyLedger::Postgres.scratch_schema_name
    admin = ShopifyLedger::Postgres::Database.new(URL)
    admin.execute("CREATE SCHEMA #{@schema}")
    admin.close
    @db = ShopifyLedger::Postgres::Database.new(ShopifyLedger::Postgres.scratch_url(URL, @schema)).migrate
  end

  def teardown
    return unless @db

    @db.execute("DROP SCHEMA #{@schema} CASCADE")
    @db.close
  end
end
