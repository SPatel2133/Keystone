# What counts as money

Which Shopify payment transactions count toward the ledger's totals, and how storage and recovery work.

## Payment kinds, statuses and currencies

The worker and reconciliation store every transaction Shopify reports for an
order, with its latest status, in `payment_events`. Only `SUCCESS` sales,
captures and refunds move money, and those also go to the insert-only
`transactions` table that the totals are built from.

| Case | Behaviour |
| --- | --- |
| `SALE`, `CAPTURE` (partial or multiple against one `AUTHORIZATION`), `REFUND` | Count when `SUCCESS`. A capture keeps its `parentTransaction` ID. |
| `AUTHORIZATION`, `VOID`, `CHANGE`, `EMV_AUTHORIZATION`, `SUGGESTED_REFUND` | Recorded in `payment_events`, never in totals. |
| `PENDING`, `AWAITING_RESPONSE` or `UNKNOWN`, then `SUCCESS` | The payment counts when a fetch first shows `SUCCESS`. |
| A stale fetch shows an open status after a final one | Ignored. The stored final status stays. |
| A final status changes to another (`SUCCESS` to `FAILURE`) | Rejected. The delivery retries and then parks. |
| Buyer pays in another currency | Shop money is counted. `presentmentMoney` is stored next to it and never converted. |
| Presentment money in the shop currency but with a different amount | Rejected. |
| Refund or capture in a different shop currency from its parent | Rejected. |
| Refund larger than collected, or captures larger than their authorization | Recorded as Shopify reports them. Listed under `review` in `bin/shopify-audit` and counted under `payments` in `bin/shopify-status`. |
| BHD (3 decimals), JPY (0 decimals) | Amounts stay exact strings, for example `1.234`. Totals keep at least two decimals, so 4,000 JPY shows as `4000.00`. |

Chargebacks and disputes are out of scope. In Admin GraphQL `2026-10` they are
`ShopifyPaymentsDispute` objects, available only for Shopify Payments, not
order transaction kinds. The money movement they cause shows up as transactions
on the order.

## Storage and recovery

- Verify the Shopify signature over the raw body before JSON parsing. Store only shop, delivery ID, topic, and order ID plus processing metadata. Return HTTP 200 after committing a new delivery or confirming a matching retry. Reusing the same shop and delivery ID for a different order or topic returns HTTP 409. The first delivery remains available to the worker.
- The worker fetches a complete order transaction set through Admin GraphQL `2026-10` outside the SQLite write transaction. It requires an exact transaction count and distinct IDs. It counts successful sales and captures as collected, and successful refunds as positive refunds. Net is collected minus refunded. Totals are exact decimal strings separated by shop and shop currency. They describe observed order payment transactions.
- Worker writes and the inbox processed flag commit together. A delivery ID deduplicates HTTP retries, and a transaction ID deduplicates payment effects across different deliveries. Shopify webhook delivery order is irrelevant because each accepted delivery points to the current order transactions.
- Reconciliation reads a fixed window of changed orders using `UPDATED_AT`. It saves the start of the first seven-day window before fetching page one. A retry keeps that starting point even if the first scan failed days ago. After a successful run, later scans start five minutes before the completed checkpoint. Failed scans can leave imported orders durable while preserving the checkpoint for replay. Recovery covers the chosen window and the shop's authorized order history.
- Each window is a durable `reconciliation_runs` row. After every fully applied page, the run stores the next page cursor. A failed or killed run resumes at the first page it had not applied, then a fresh window runs up to now. Resuming is safe because the window's upper bound is fixed. An order updated after the failure leaves this window and falls inside the next one, which starts five minutes before this window's end. If a saved cursor fails on its first reuse (for example, because it expired), the next attempt rescans the window from page one. Repeated pages are idempotent because payments are identified by transaction ID. Only one unfinished run per shop can exist.
- The schema is versioned. Each command compares the database's table definitions with every known version and applies only the later migrations, all in one SQLite transaction. SQLite DDL is transactional, so a failed upgrade leaves the previous version intact and a later command can retry it. Commands verify the application tables before reporting merchant totals. An unrecognized database produces an error and is not modified.
- The ledger file uses SQLite write-ahead logging, flushed on every commit (`synchronous = FULL`, plus `fullfsync` on macOS). It has `-wal` and `-shm` files beside it while in use, so copy it with `bin/shopify-backup`, not `cp`. To restore a backup, stop every process, delete those two files, then put the backup in place. Write-ahead logging needs a local disk, not a network share.
- The demo proves recovery from process death on one host. `test/shopify/power_loss_test.rb` simulates power loss by cutting the log at every frame boundary and inside every frame. It assumes the disk honours flushes, and no real power cut was tested. Multi-host operation is outside the verified scope.

[Shopify webhook verification](https://shopify.dev/docs/apps/build/webhooks/verify-deliveries) ·
[Order transaction schema](https://shopify.dev/docs/api/admin-graphql/2026-10/objects/OrderTransaction) ·
[Order reconciliation query](https://shopify.dev/docs/api/admin-graphql/2026-10/queries/orders)
