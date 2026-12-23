require "minitest/autorun"
require "minitest/mock"
require_relative "../support/postgres_own_schema"
require_relative "../support/shopify_postgres_port"

# The other SQLite tests, run against PostgreSQL, without those that build SQLite objects in the test process or
# depend on SQLite's file, locks, triggers or PID claims. postgres_test.rb covers
# leases, crashes and lock waits for PostgreSQL.
{
  "operations_test" => [:ShopifyOperationsTest, []],
  "operations_edge_test" => [:ShopifyOperationsEdgeTest, []],
  "operations_race_test" => [:ShopifyOperationsRaceTest, %i[test_delivery_retry_refuses_a_row_that_became_processed_after_read]],
  "ledger_test" => [:ShopifyLedgerTest, %i[test_before_commit test_after_commit test_webhook_write_lock_returns_retryable_error
                                           test_worker_rolls_back_ledger_when_processing_flag_write_fails]],
  "payment_domain_test" => [:ShopifyPaymentDomainTest, %i[test_stale_unknown_payment_event_read_does_not_overwrite_success
                                                          test_rows_from_the_previous_schema_gain_presentment_money_without_changing_amounts]],
  # The PostgreSQL status command takes several shops; see the override below.
  "status_test" => [:ShopifyStatusTest, %i[test_status_surfaces_unreadable_totals_and_rejects_bad_arguments]],
  "audit_test" => [:ShopifyAuditTest, []],
  # The rest is about SQLite's file, or about no database at all.
  "exporter_test" => [:ShopifyExporterTest, %i[test_a_ledger_it_cannot_read_is_an_error_and_not_an_empty_report
                                               test_servers_listen_only_on_this_machine_unless_told_otherwise
                                               test_a_listen_address_that_is_not_an_address_is_refused]],
  # The PostgreSQL status command takes several shops, so this usage check differs.
  "fleet_test" => [:ShopifyFleetTest, %i[test_status_exposes_prometheus_counts_without_money]],
  "recovery_regression_test" => [:ShopifyRecoveryRegressionTest, []],
  "isolation_regression_test" => [:ShopifyCurrencyTest, []],
  "webhook_identity_test" => [:WebhookIdentityTest, []],
  "api_resilience_test" => [:ShopifyApiResilienceTest, []],
  "resumable_reconciliation_test" => [:ShopifyResumableReconciliationTest, %i[test_final_page_progress_resumes_without_refetching_orders]]
}.each do |file, (name, except)|
  Object.const_set("ShopifyPostgres#{name.to_s.delete_prefix("Shopify")}Port",
                   ShopifyPostgresPort.port(port_source(file, name), except: except))
end

class ShopifyPostgresStatusTestPort
  def test_status_surfaces_unreadable_totals_and_rejects_an_unknown_shop
    ShopifyFixture.run do |run|
      assert_empty run.summary.fetch("totals")
      run.read("INSERT INTO transactions (shop, transaction_id, order_id, currency, kind, amount) VALUES (?, ?, ?, ?, ?, ?)",
               [ShopifyFixture::ALPHA, "gid://shopify/OrderTransaction/9", ShopifyFixture::ORDER, "CASH", "SALE", "1.00"])
      shops, code = status(run, ShopifyFixture::ALPHA)
      assert_equal 2, code
      assert_match(/currency/, shops.first.fetch("totals_error"))
      assert_equal 1, shops.first.fetch("transactions").fetch("unknown_source")

      stdout, stderr, process = run.command("bin/shopify-status", "unknown.myshopify.com")
      assert_equal 1, process.exitstatus
      assert_empty stdout
      assert_match(/ArgumentError/, stderr)
    end
  end
end
