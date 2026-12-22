# Gives a test process its own PostgreSQL schema, so files that drop and
# recreate the ledger's tables can run at the same time. bin/shopify-check asks
# for it when it runs one process per file. Load this before anything that reads
# SHOPIFY_LEDGER_POSTGRES_URL.
require "minitest"
require_relative "../../lib/event_consumer/bundle"

if ENV["SHOPIFY_TEST_OWN_SCHEMA"] == "1" && (base = ENV["SHOPIFY_LEDGER_POSTGRES_URL"])
  require_relative "../../lib/shopify_ledger/postgres"
  schema = ShopifyLedger::Postgres.scratch_schema_name
  run_on_base = lambda do |statement|
    db = ShopifyLedger::Postgres::Database.new(base)
    db.execute(statement)
  ensure
    db&.close
  end
  run_on_base.call("CREATE SCHEMA #{schema}")
  Minitest.after_run { run_on_base.call("DROP SCHEMA #{schema} CASCADE") }
  ENV["SHOPIFY_LEDGER_POSTGRES_URL"] = ShopifyLedger::Postgres.scratch_url(base, schema)
end
