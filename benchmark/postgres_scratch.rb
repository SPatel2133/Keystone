require_relative "../lib/event_consumer/bundle"
require_relative "../lib/shopify_ledger/postgres"

# Points SHOPIFY_LEDGER_POSTGRES_URL at a scratch schema for one benchmark run,
# so it never touches the rows already there, and returns a connection to it.
def postgres_scratch
  base_url = ENV.fetch("SHOPIFY_LEDGER_POSTGRES_URL")
  schema = ShopifyLedger::Postgres.scratch_schema_name
  plain = ShopifyLedger::Postgres::Database.new(base_url)
  plain.execute("CREATE SCHEMA #{schema}")
  ENV["SHOPIFY_LEDGER_POSTGRES_URL"] = ShopifyLedger::Postgres.scratch_url(base_url, schema)
  db = nil
  at_exit do
    db&.close
    plain.execute("DROP SCHEMA IF EXISTS #{schema} CASCADE")
    plain.close
  end
  # Loaded only now: it reads the URL once.
  require_relative "../test/support/shopify_postgres_port"
  db = ShopifyLedger::Postgres::Database.new(ENV.fetch("SHOPIFY_LEDGER_POSTGRES_URL")).migrate
end
