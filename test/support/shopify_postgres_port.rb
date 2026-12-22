require_relative "shopify_fixture"
require_relative "../../lib/shopify_ledger/postgres" if ENV["SHOPIFY_LEDGER_POSTGRES_URL"]

# Runs tests written for the SQLite commands against PostgreSQL: the webhook
# server stores into PostgreSQL, each command is replaced by its
# bin/shopify-pg-worker form, and the test's queries read the same database.
module ShopifyPostgresPort
  URL = ENV["SHOPIFY_LEDGER_POSTGRES_URL"]

  module Run
    COMMANDS = {
      "bin/shopify-worker" => [], "bin/reconcile" => ["reconcile"], "bin/shopify-summary" => ["summary"],
      "bin/shopify-deliveries" => ["deliveries"], "bin/shopify-audit" => ["audit"], "bin/shopify-status" => ["status"]
    }.freeze

    HOOKS = { "test/support/shopify-worker-with-hooks" => "test/support/shopify-pg-worker-with-hooks" }.freeze

    attr_accessor :postgres

    # The PostgreSQL command exits 64 for bad arguments, where the SQLite
    # commands exit 1 and name the error class. Tests are written for the latter.
    UsageExit = Struct.new(:exitstatus) do
      def success? = false
      def exited? = true
    end

    def self.extended(run)
      run.instance_variable_get(:@environment).merge!("SHOPIFY_LEDGER_INBOX" => "postgres",
                                                      "SHOPIFY_LEDGER_POSTGRES_URL" => URL)
    end

    def command(relative, *args, seam: nil)
      return super(HOOKS.fetch(relative, relative), *args, seam: seam) unless COMMANDS.key?(relative)

      stdout, stderr, status = super("bin/shopify-pg-worker", *COMMANDS.fetch(relative), *args, seam: seam)
      return [stdout, stderr, status] unless status.exitstatus == 64

      [stdout, stderr.sub("shopify ledger: ", "shopify ledger: ArgumentError: "), UsageExit.new(1)]
    end

    def spawn(relative, *args)
      return super unless COMMANDS.key?(relative)

      super("bin/shopify-pg-worker", *COMMANDS.fetch(relative), *args)
    end

    # SQLite answers a comparison with 1 or 0.
    def read(sql, parameters = [])
      postgres.execute(sql, parameters).map { |row| row.map { |value| { true => 1, false => 0 }.fetch(value, value) } }
    end
  end

  # A subclass of the SQLite test class without the tests named in `except`,
  # which are about SQLite itself.
  def self.port(original, except: [], &overrides)
    Class.new(original) do
      include ShopifyPostgresPort
      except.each { |name| undef_method name }
      class_eval(&overrides) if overrides
    end
  end

  def setup
    skip "set SHOPIFY_LEDGER_POSTGRES_URL to run the PostgreSQL tests" unless URL
    @postgres = ShopifyLedger::Postgres::Database.new(URL)
    @postgres.execute("DROP TABLE IF EXISTS #{ShopifyLedger::Postgres::TABLES.join(', ')}")
    @postgres.migrate
    super
  end

  def teardown
    super
    @postgres&.close
  end

  def run
    original = ShopifyFixture.method(:run)
    redirected = lambda do |&block|
      original.call do |fixture|
        # A test that opens several fixtures expects each to start empty.
        @postgres.execute("TRUNCATE #{(ShopifyLedger::Postgres::TABLES - ["schema_migrations"]).join(", ")} RESTART IDENTITY")
        fixture.extend(Run).postgres = @postgres
        block.call(fixture)
      end
    end
    ShopifyFixture.stub(:run, redirected) { super }
  end
end

# A test class from ../shopify. Loading its file would also run its SQLite tests
# a second time, so the class is dropped again unless something else loaded it.
def port_source(file, class_name)
  loaded = Object.const_defined?(class_name)
  require_relative "../shopify/#{file}"
  original = Object.const_get(class_name)
  Minitest::Runnable.runnables.delete(original) unless loaded
  original
end
