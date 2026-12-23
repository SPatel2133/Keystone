# Operating the ledger

Commands for checking, backing up, maintaining, retrying and auditing a running ledger, and for moving shops between databases.

```sh
bin/shopify-status                                   # every configured shop
bin/shopify-status example.myshopify.com
bin/shopify-status --prometheus                      # metrics text for a scraper
bin/reconcile --all                                  # every configured shop, e.g. from cron
bin/shopify-backup /backups/ledger-$(date +%F).sqlite3
bin/shopify-maintain                                 # VACUUM in a quiet period; refuses while a writer is active
bin/shopify-deliveries list example.myshopify.com --state parked
bin/shopify-deliveries retry example.myshopify.com WEBHOOK_ID
bin/shopify-audit example.myshopify.com --order gid://shopify/Order/101
```

- `bin/shopify-status` reads one consistent SQLite snapshot per call. For each
  shop it reports pending, failing, parked and processed deliveries, the age
  of the oldest pending delivery, the open and last completed reconciliation
  run, the checkpoint age, which transactions came from webhooks versus
  reconciliation repair, and the totals. It exits 0 when every shop is healthy
  and 2 when a shop needs attention, so a cron job or probe can alert on it.
  `reasons` explains each problem: parked deliveries, a pending delivery
  waiting over 15 minutes, a failed reconciliation run, a checkpoint over two
  hours old, reconciliation that has never completed, or unreadable totals.
- `--prometheus` prints the same counts and ages in Prometheus text format: health, deliveries by state, oldest pending age, checkpoint age, open runs and transactions by source. The exit status is the same as for JSON. Money totals are left out on purpose: metric samples are floats, and totals must stay exact.
- `bin/reconcile --all` reconciles each configured shop in turn and prints one result per shop. A shop that fails is reported, does not stop the others, and makes the command exit 1. Its run stays resumable.
- `bin/shopify-backup DEST` copies the live database with SQLite's online backup API while webhooks and workers keep writing. The copy is one committed snapshot, so every processed delivery has its payments. It passes `PRAGMA integrity_check` and the current schema check before it is renamed into place. The command refuses to overwrite an existing file and never leaves a partial copy. It prints the copy's delivery, transaction and per-shop totals so they can be compared with the live database.
- `bin/shopify-restore BACKUP` puts a backup in the ledger's place. **Stop the webhook server and workers first**; it refuses while anything has the ledger open. It checks the backup, keeps the ledger it replaces beside the new one, and never deletes it. Then run `bin/reconcile --all` to repair anything that happened after the backup. Do not copy a backup into place by hand: SQLite would replay the old write-ahead log over it. If someone does, a running server answers 503 `storage_replaced` instead of carrying on.
- `bin/shopify-maintain` checks the schema and runs VACUUM in SQLite exclusive locking mode, so no webhook or worker writes between the check and the rebuild. It compares per-shop totals before and after the VACUUM. **Stop the webhook server and workers first.** They keep the file open, so while one is running it exits 1 with "busy". Shopify retries the webhooks it could not deliver.
- After `max_attempts` failed attempts (1 to 1000, default 12) a delivery is
  **parked**. The worker never selects it again, so a poison order cannot use
  up worker time, and other orders keep flowing. `bin/shopify-deliveries list`
  shows deliveries by state with attempt counts, the last error and
  timestamps. `retry` gives one parked or failing delivery a fresh attempt
  budget and records the requeue. It refuses a processed delivery because its
  effects are final, and it refuses an unknown delivery ID.
- `bin/shopify-audit` explains a total. Each stored transaction lists the
  delivery (`recorded_by: delivery`, `reference: WEBHOOK_ID`) or reconciliation
  run (`reconciliation`, run ID) that first recorded it, plus the time it was
  recorded. `--order` adds that order's totals and every webhook delivery that
  referenced it. Rows written before provenance tracking report `unknown`.
- The worker, reconciliation and Admin retries write one JSON object per line
  on stderr, for example `{"event":"delivery_parked","shop":...,"delivery":...,"attempt":12,"error":...}`.
  Logs carry identifiers and outcomes only, never tokens or webhook bodies.

## Health and metrics

`GET /healthz` on the webhook server answers 200 when the ledger can take a
delivery and 503 when it cannot. `GET /metrics` returns Prometheus text: responses
by status and reason, acknowledgment times, how many webhooks each commit stored,
open connections, and requests signed with an old secret. `bin/shopify-status
--prometheus` covers the ledger itself. `bin/shopify-exporter` serves that same text
at `/metrics` on port 9293 (`SHOPIFY_LEDGER_EXPORTER_PORT`), for a scraper that cannot
run a command. It answers 503 when it cannot read the ledger. A
[Grafana dashboard](../deploy/kubernetes/demo/dashboards/keystone.json) and
[alert rules](../deploy/kubernetes/demo/alerts.yaml) use both pages.

Every response is also one JSON line on stderr, with the status, reason, shop,
webhook ID and duration. Bodies, signatures and secrets are never logged.

Worth an alert: any rise in 401s, 503s above a few percent, `/healthz` failing,
parked deliveries, and a reconciliation checkpoint over two hours old.

## When reconciliation cannot read an order

An order whose data cannot be recorded is set aside, and the rest of the shop's
orders continue. `bin/reconcile` reports `parked_orders`, `bin/shopify-status`
exits 2, and `bin/shopify-deliveries list SHOP --state parked` shows the order and
the reason. Once it is fixed, retry it like any parked delivery.

When Shopify answers for the other orders on a page but keeps returning an internal
error for one, that order is left to the workers, which try it again with growing
waits. `bin/reconcile` reports it under `queued_orders`. An error that affects the
whole shop, such as a revoked token or an outage, still stops the run.

If this machine's clock was ahead during a run, `bin/shopify-status` says the
checkpoint is in the future. Fix the clock and reconcile: the scan restarts from
the last window that had really ended.

## Files beside the ledger

SQLite keeps `-wal` and `-shm` files next to the ledger while it is in use. Keystone
adds a small `.turn` file, a queue that lets writers take turns instead of fighting
for SQLite's lock. It holds no data and is safe to leave in place. If it cannot be
used, for example on a filesystem without locks, everything still works, more slowly
under load, and the log says `ledger_turnstile_unavailable` once.

## Routing shops to databases and moving a shop

A config can name extra SQLite files and route shops to them:

```json
{ "database": "shopify.sqlite3",
  "databases": { "eu": "eu.sqlite3" },
  "shops": { "beta.myshopify.com": { "token": "...", "database": "eu" } } }
```

Webhooks, reconciliation, summary, status, audit and the delivery tools follow
the route. Shops without a route use `database`. A worker drains one file:
`SHOPIFY_LEDGER_DATABASE=eu bin/shopify-worker --drain`. `bin/shopify-backup` and
`bin/shopify-maintain` honour the same variable and report totals only for the
shops routed to that file.

`bin/shopify-move-shop SHOP --to NAME` moves a shop in three steps:
1. It copies every inbox, ledger, payment-event and reconciliation row for the shop in one transaction. The copy is compared row for row with the source before commit.
2. It switches the route by atomically replacing the config file (write, fsync, rename).
3. It deletes the shop's rows from every other database, but only if every delivery and payment in them also exists in the routed copy.

A crash after step 1 leaves the old route and an orphan copy, which the next run
replaces. A crash after step 2 leaves the new route and a stale old copy, which
the next run deletes, even after it has gone stale. If the old file has
deliveries or payments that the routed copy lacks (a process still on the old
route), cleanup refuses and leaves them for an operator.

Stop ingest and workers for the shop before moving it, because running
processes keep the route they loaded. Shopify retries webhooks that get no
`200`, so a short ingest pause loses nothing.
