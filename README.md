# Keystone

A crash-safe Shopify payments ledger in Ruby, with SQLite and PostgreSQL backends.

`bin/shopify-ops-demo`: order 102 is parked after two HTTP 503 failures and retried after the cause is fixed; reconciliation fails on page 2 and resumes there; `bin/shopify-audit` traces each transaction to its source.

![Keystone ops demo](docs/demo.gif)

**Measured** on an Apple M5 ([conditions and limits](VERIFICATION.md#five-changes-measured)):

- **About 2,500 webhooks/s** acknowledged, each flushed to disk first, with 32 concurrent senders and no workers running.
- **30 SIGKILLs under that load:** 20,496 webhooks acknowledged, none lost, none stored twice.
- **About 200 orders/s** from one worker process, against a simulated API that takes 50 ms to answer.
- **Under half a second instead of 108 s** for a healthy shop to finish while another shop's API is down.
- **2,628 simulated power cuts** at different points in the log, each recovering every acknowledged webhook.
- Exact totals on [11 real Shopify development-store orders](#verified-against-a-real-shopify-store).

The sequence-based consumer keeps a running balance correct when events arrive out of order, arrive twice, or commit just before the sender loses its acknowledgment.

[![Verify Keystone](https://github.com/SPatel2133/keystone/actions/workflows/verify.yml/badge.svg?branch=main)](https://github.com/SPatel2133/keystone/actions/workflows/verify.yml?query=branch%3Amain)

With Ruby 3.4.13 active, reproduce the crash demo from the project root:

```sh
bundle install && bin/demo
```

The cursor is the last sequence applied to the balance. Sequence 3 can be durable while the cursor waits at 1. Each kill below starts from that same gap on a fresh database.

```text
  1, delta 5 -> {"status":"accepted","seq":1,"cursor":1,"balance":5}
  3, delta 2 -> {"status":"accepted","seq":3,"cursor":1,"balance":5}
  2, delta -1 -> {"status":"accepted","seq":2,"cursor":3,"balance":6}

Kill before_commit on a separately seeded ledger
  Signal 9, 0 stdout bytes
  SQLite before retry: {"events":[[1,5],[3,2]],"checkpoint":[1,"5"]}
  Retry 2:-1 -> {"status":"accepted","seq":2,"cursor":3,"balance":6}
Kill after_commit_before_ack on a separately seeded ledger
  Signal 9, 0 stdout bytes
  SQLite before retry: {"events":[[1,5],[2,-1],[3,2]],"checkpoint":[3,"6"]}
  Retry 2:-1 -> {"status":"duplicate","seq":2,"cursor":3,"balance":6}

Try to change event 3 to +9 -> {"error":"conflict","seq":3}
```

```mermaid
flowchart LR
    A[stdin request] --> B[Validate] --> C[BEGIN IMMEDIATE]
    C --> D[Record event and drain contiguous keys] --> E[Write checkpoint]
    E -->|SIGKILL before_commit| F[COMMIT]
    F -->|SIGKILL after_commit_before_ack| G[Emit receipt]
```

Run `bin/shopify-demo` for the merchant example: a CAD 100.00 sale and CAD 25.00 refund produce CAD 75.00 net after crash recovery or reconciliation. Both demos use disposable databases.

[Machine trace](evidence.jsonl) · [90-second whiteboard walkthrough](docs/interview.md) · [Architecture and invariants](docs/architecture.md) · [Benchmark](#benchmark) · [Verification](VERIFICATION.md)

## Shopify order and refund ledger

The Shopify path uses a separate SQLite database and leaves the sequence-based
consumer available through `bin/ledger`. Run `bin/shopify-check` for the
black-box Shopify suite and `bin/shopify-demo` for the replay and reconciliation
demo. Both use disposable databases and a local fake Shopify GraphQL server.
They require no Shopify account, credentials, or webhook tunnel.

### Verified against a real Shopify store

The ledger also ran against a Shopify development store with 11 orders. Live `orders/updated` and `refunds/create` webhooks arrived through a temporary tunnel, and `bin/reconcile` filled in the rest. The stored totals matched Shopify exactly: USD collected `422.72`, refunded `104.99`, net `317.73`. Shopify's manual test gateway allows only one capture per authorization, so multiple partial captures are covered by the fake-Admin tests and the fuzzer instead ([details](VERIFICATION.md#real-shopify-development-store)).

```sh
bundle check
bin/check
bin/shopify-check
bin/shopify-demo
bin/shopify-ops-demo
bin/shopify-demo --evidence > shopify-evidence.jsonl
```

`bin/shopify-ops-demo` is a deterministic, self-checking walkthrough of the
operating commands. A poison delivery is parked, flagged by
`bin/shopify-status` and recovered with `bin/shopify-deliveries retry`. A
reconciliation run fails on page 2 and then resumes at page 2.
`bin/shopify-audit` traces each total to the delivery or reconciliation run
that recorded it. `bin/shopify-backup` writes a verified online snapshot whose
totals match the live ledger. Finally, `bin/shopify-move-shop` is SIGKILLed
after copying the shop to another database. The old route keeps serving, and
rerunning the command finishes the move with unchanged totals.

See the [Shopify verification runs](VERIFICATION.md#shopify-verification) and
[recorded demo evidence](shopify-evidence.jsonl).

Both consumers share one lockfile. CI uses the Ruby version in `.ruby-version` on Ubuntu 22.04.

### Running the Shopify commands

Set `SHOPIFY_LEDGER_CONFIG` to the path of a local JSON configuration. The
database path is resolved relative to that file. Keep the file outside version
control and use a different database from the original ledger.

```json
{
  "database": "shopify.sqlite3",
  "secret": "REPLACE_WITH_APP_CLIENT_SECRET",
  "shops": {
    "example.myshopify.com": {
      "token": "REPLACE_WITH_ADMIN_ACCESS_TOKEN"
    }
  }
}
```

```sh
export SHOPIFY_LEDGER_CONFIG=/path/to/shopify-ledger.local.json
bin/shopify-webhook
```

The service listens on IPv4 localhost at port 9292 by default. Set
`SHOPIFY_LEDGER_PORT` to change it. Register `orders/updated` and
`refunds/create` on an HTTPS endpoint that routes `POST /webhooks` to the
service and limits request body size. For order reads, use a configured shop token with `read_orders` and
Shopify's applicable data permissions. Trusted configuration selects the
destination and token. The HTTP loopback override is used by the synthetic
fixtures.

From another terminal with the same configuration:

```sh
bin/shopify-worker --once
bin/shopify-worker --drain            # until idle; add --limit N to cap outcomes
bin/shopify-worker --watch            # drain, poll every second; SIGTERM finishes running fetches, then stops
bin/shopify-summary example.myshopify.com
bin/reconcile example.myshopify.com
```

`--once` processes one eligible delivery. It reports `processed`, `idle`,
`retry` or `parked`. A retry exits nonzero and defers the delivery for 2, 4, 8,
16, 32, then at most 60 seconds per attempt. Shops take turns, starting with the
one that has the oldest eligible delivery, and each turn takes that shop's
oldest. The worker can process other orders while a failure backs off.
`--drain` repeats until no delivery is eligible and prints counts such as
`{"processed":12,"retry":1,"parked":0,"status":"idle"}`. It exits 1 if any
delivery was deferred or parked, or if storage failed.

Set `"worker_concurrency"` (1 to 64, default 1) to let one `--drain` or
`--watch` process fetch that many orders at the same time. One thread does all
the database work: each transaction records every fetch that has finished and
claims the next deliveries. A payment that cannot be recorded rolls back only
its own delivery. One shop can hold at most `"worker_shop_concurrency"` slots
(half by default). A shop whose last fetch timed out, was throttled or returned
a 5xx keeps one slot until a fetch succeeds.

Several workers can drain one database at once. Each worker claims a delivery
in a short write transaction before fetching it, so concurrent workers never
spend Admin API calls on the same delivery. A claim lasts for the longest
possible fetch. If the claiming process has exited, another worker takes the
claim over immediately, so a killed worker's delivery is retried at once.
Workers wait up to 5 s for the SQLite write lock. The webhook keeps a 250 ms
wait so that it can answer 503 well within Shopify's delivery timeout.

Shopify often sends several `orders/updated` webhooks for one order in quick
succession. Every delivery for the order that was committed before a fetch
started is answered by that fetch, so the worker completes those deliveries in
the same transaction as the payments (`coalesced_deliveries` in the log). A
delivery that arrives during the fetch is newer than the fetched state, so it
gets its own fetch. Parked deliveries are never completed this way.

Each Admin API request is retried inside one attempt on HTTP 429, 500, 502,
503 and 504, on GraphQL `THROTTLED`, and on connection errors. Waits are 0.25 s
then doubling, and `Retry-After` is honoured up to 2 s. Set `api_attempts`
(1 to 10, default 3) in the configuration to change this, and
`api_read_timeout` (0.05 to 60 seconds, default 10) to change how long a request
waits for a response. A read timeout counts as a connection error. Every query is
read-only, so retrying one never changes Shopify state. Malformed or
incomplete responses are not retried; they count as a failed attempt. The client
also reads GraphQL query cost from `extensions.cost`. A `THROTTLED` retry waits
until the bucket has refilled enough for the requested cost. When a successful
call leaves less than the cost of another such query, the client waits before
the next call. That wait is logged as `admin_api_pacing`. Both waits are capped
at 2 s.

### Operating the ledger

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

### Payment kinds, statuses and currencies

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

### PostgreSQL backend (workers on several machines)

`bin/shopify-pg-worker --once | --drain | reconcile SHOP | status [SHOP...] | summary SHOP | audit SHOP [--order GID] | deliveries list|retry ...`
runs the same code against PostgreSQL as against SQLite: the payment rules
(`Payments.apply`, `observe`, `review`), resumable reconciliation, the status
report, audit, and delivery listing and retry. Everything except the payment
rules goes through `Postgres::Store`. Reports read one
`REPEATABLE READ READ ONLY` snapshot. It needs
`SHOPIFY_LEDGER_POSTGRES_URL` and the optional gem group
(`bundle config set --local with postgres && bundle install`).

A worker claims the oldest eligible delivery in one statement:
`UPDATE inbox SET claimed_by = ?, claimed_until = now + 60 WHERE id = (SELECT … FOR UPDATE SKIP LOCKED LIMIT 1) RETURNING …`.
The claim is a lease, not a PID, because a PID means nothing on another host.
A worker that dies keeps its lease until it expires. The Admin fetch runs
outside any transaction. Completion locks the inbox row (`FOR UPDATE`) and
commits the payments together with every same-order delivery up to the
pre-fetch fence.

`ruby benchmark/shopify_drain.rb ORDERS LATENCY_MS UPDATES postgres` measures
PostgreSQL drains the same way as the SQLite drain benchmark.

`test/shopify/postgres_test.rb` runs when `SHOPIFY_LEDGER_POSTGRES_URL` is set,
and CI provides a `postgres:16` service container. Four workers with different
machine IDs drain 40 deliveries with exactly 40 Admin fetches. The tests also
cover workers SIGKILLed before and after commit, and backoff then parking.

`SHOPIFY_LEDGER_INBOX=postgres bin/shopify-webhook` stores deliveries in the
same PostgreSQL inbox, still after HMAC verification and before the `200`.
Requests share one connection behind a mutex. A redelivery with a different
topic or order gets `409`, and a database error returns `503` with
`Retry-After`. If the server drops the connection, that one delivery gets `503`
and the connection is reset for the next one. The variable is separate from the URL, so a configured URL alone
never moves ingest. Backup, maintenance and shop moves are SQLite-only. On
PostgreSQL those jobs belong to the database's own tools: `pg_dump` takes one
consistent snapshot while workers keep writing, `VACUUM` and autovacuum replace
`bin/shopify-maintain`, and logical replication or a per-shop `COPY` would
replace a file-to-file move. The project does not wrap them, because they are
not tested here.

### Routing shops to databases and moving a shop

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

### Randomized crash testing

`bin/shopify-fuzz [--seed N] [--steps N] [--runs N] [--processes]` expands each
seed into a random sequence of operations over two or three shops, two
currencies and 1–20 orders. It then checks the ledger against a reference model
of the fake Admin API's ground truth.

The operations include:
- new, duplicate and refund deliveries;
- workers that crash before or after commit, and claims left by dead workers;
- Admin API faults: 429, 500, 503, `THROTTLED` and real read timeouts (the fuzzer sets `api_read_timeout` to 0.2 s);
- order changes, with or without a webhook;
- operator retries, backups and maintenance;
- reconciliation runs whose pages fail.

`--processes` adds real `--drain` processes running concurrently, and workers
SIGKILLed mid-fetch.

`--postgres` runs the same operation lists against the PostgreSQL worker and
reconciliation. It needs `SHOPIFY_LEDGER_POSTGRES_URL`. Backups, maintenance
and shop moves are SQLite-only, so on PostgreSQL they are no-ops. A dead
worker's claim is a lease held by another machine, and "time passes" expires
leases. Every third worker step runs two workers at once on separate
connections, so completions of one order race inside PostgreSQL. A run that
does not finish within `SHOPIFY_FUZZ_RUN_TIMEOUT` seconds (default 120) counts
as a failure, so a hang is shrunk and saved for replay like any other bug.
With `--processes` it also starts 2–4 `bin/shopify-pg-worker --drain`
processes with different machine IDs, and SIGKILLs a worker mid-fetch.

After every step it checks that:
1. No `(shop, transaction_id)` is stored twice.
2. Every stored transaction matches the ground truth for shop, order, currency, kind and amount.
3. No delivery is both processed and parked, and no claim belongs to a live non-worker process.
4. Reconciliation checkpoints never move backwards.

A final settle phase clears faults, retries parked deliveries, drains, and
reconciles every shop. The stored set must then equal the ground truth, and the
per-currency totals must match the model as exact strings.

On a failure, the run is shrunk by dropping operations one at a time and
written to `tmp/fuzz-failure-SEED.json`. `bin/shopify-fuzz --replay FILE`
replays it. `bin/shopify-check` runs fixed seeds: 25 runs × 200 steps in
process and 3 runs × 60 steps with processes.

### Storage and recovery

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

## Warehouse inventory walkthrough

From the project root, install the locked dependencies if needed. Run the inventory demo to exercise crash recovery.

```sh
bundle check || bundle install
project="$PWD"
"$project/bin/inventory-demo"
```

The warehouse opens with 20 units. Its ledger balance tracks *adjustments*. Watch scan 3 wait behind a gap, then watch SQLite after the child dies while acknowledging scan 2. The retry should leave 25 units on hand.

Output from `bin/inventory-demo` on Ruby 3.4.13

```text
Opening stock is 20 units. The ledger records adjustments starting at zero.
Scan 1 (+10) accepted. Cursor 1, adjustment +10, 30 units on hand.
Scan 3 (-2) accepted. Cursor 1, adjustment +10, 30 units on hand.
Waiting for scan 2. Scan 3 is already stored.
Scan 2 (-3) committed. SIGKILL (9) before acknowledgment, 0 stdout bytes.
SQLite before retry: rows=[[1,10],[2,-3],[3,-2]] checkpoint=[3,"5"]
Retry scan 2: {"status":"duplicate","seq":2,"cursor":3,"balance":5}
20 opening units + 5 adjustment units = 25 units on hand.
```

To inspect a stalled stream yourself, run the following from that same shell. The two deliveries create a ledger in a new temporary directory.

```sh
(
  cd "$(mktemp -d)" || exit 1
  printf '%s\n' '{"op":"deliver","seq":1,"delta":10}' | "$project/bin/ledger"
  printf '%s\n' '{"op":"deliver","seq":3,"delta":-2}' | "$project/bin/ledger"
  "$project/bin/doctor"
)
```

The doctor reads the caller's ledger in one SQLite snapshot. Here the applied balance is +10, and scan 3 is already stored. Receiving scan 2 will allow both adjustments to apply.

Doctor supports the original ledger's rollback journal. It reports a missing ledger without creating a file and refuses externally configured WAL mode before SQLite can create sidecars.

## Benchmark

`ruby benchmark/shopify_drain.rb` drains 200 deliveries against a fake Admin API that answers in 50 ms. One worker processed 17.9 deliveries/s and eight processed 122.8/s, with exactly one fetch per delivery ([results](VERIFICATION.md#concurrent-workers)).

`ruby benchmark/shopify_ingest.rb` measures webhook acknowledgments under concurrent senders and drain workers ([results](VERIFICATION.md#webhook-ingest-under-contention)).

Webhooks that arrive together share one fully flushed commit, and write-ahead logging makes that commit cheaper. With 32 concurrent senders and no drain workers, the two raised intake from about 72 to 2,500 acknowledgments per second on an Apple M5 at the same durability setting ([results and limits](VERIFICATION.md#five-changes-measured)). `ruby benchmark/shopify_isolation.rb` measures how long a healthy shop waits during another shop's outage. `ruby benchmark/shopify_kill.rb` kills the server under that load and checks that no acknowledged delivery is lost.

`ruby benchmark/shopify_operations.rb` times claiming a delivery and `bin/shopify-status` against 50,000 parked and 50,000 processed deliveries, and claiming with up to 5,000 shops waiting ([results](VERIFICATION.md#measured-boundary-parked-history)).

Run `bin/benchmark --full` for the 100,000-event workload, or `bin/benchmark --smoke` to check the same paths quickly. This single-writer sample used an Apple M5 with 16 GiB, Ruby 3.4.13 and SQLite 3.54.1. On Linux (Ubuntu x86_64), `bin/benchmark --full` ran ordered inserts at 917 ack/s (p50 0.96 ms, p95 1.59 ms) and identical retries at 6,516/s ([results](VERIFICATION.md#final-integrated-run)).

| Measured boundary | Samples | Throughput | p50 / p95 |
| --- | ---: | ---: | ---: |
| Ordered inserts, in-process | 100,000 | 3,716/s | 0.251 / 0.346 ms |
| Identical retries, in-process | 100,000 | 15,978/s | 0.059 / 0.067 ms |
| Ordered inserts, fresh CLI process per event | 20 | 14.35/s | 69.363 / 71.533 ms |

Each in-process call opens SQLite, takes a write reservation, commits one request and closes the database. CLI timing also includes spawning Ruby, loading Bundler, parsing and emitting JSON, and waiting for exit. With 10,000 events already buffered, one in-process gap-closing delivery took **22.549 ms**. Setup and state verification run outside the timer.

The initialized database grew from 12,288 to 901,120 bytes, or **888,832 bytes for 100,000 unique events** (8.89 bytes/event with these integer keys and +1 payloads). Replaying all 100,000 left the row count at 100,000. Rollback journal mode was DELETE, synchronous was FULL (2), and pages were 4,096 bytes. All measured sidecars were absent after close. No WAL checkpoint ran. [Full machine-readable sample](benchmark/results.json)

## Optional storage maintenance

Run `bin/maintain /path/to/ledger.sqlite3` during a quiet period. It validates the existing schema under an exclusive lock and runs SQLite VACUUM. A missing path or busy writer yields a diagnostic and a nonzero exit. Ordinary delivery never runs maintenance.

With 257 free pages, the test database shrank from 1,064,960 to 12,288 bytes. A fully live 12,288-byte fixture stayed the same size. All event identities survive, including pending rows. Deleting applied rows would let a conflicting historical retry be accepted with a different delta. Inspect the scratch reproduction with `bin/check -n /MaintenanceTest/`. [Maintenance tests](test/maintenance_test.rb)

## Setup and original demo

Tested on macOS arm64 and Linux (Ubuntu) x86_64 with Ruby 3.4.13, Bundler 4.1.0, sqlite3 gem 2.10.2 and SQLite 3.54.1. CI also runs the PostgreSQL tests against PostgreSQL 16.

Linux CI is configured for Ubuntu 22.04. To try the sequence CLI as an installed RubyGem, see the [local gem installation](VERIFICATION.md#reproduce-the-isolated-gem-install).

Run these commands from the project directory. `bin/setup` checks the Ruby
version in `.ruby-version`, installs the locked gems, and runs
`bin/shopify-ops-demo` against a scratch directory. It is safe to rerun.

```sh
bin/setup
bin/check
bin/demo
bin/demo --evidence > evidence.jsonl
```

The demo creates and removes its own scratch databases. It shows the sequence order 1, 3, 2, two real process kills, the SQLite rows before each retry, and a rejected conflict. The checked-in [evidence](evidence.jsonl) records expected and observed results, versions, and a digest of the source, test, and dependency files. See [verification](VERIFICATION.md) for the release commands and results.

Try the production entry from an unrelated directory.

```sh
project="$PWD"
scratch="$(mktemp -d)"
(
  cd "$scratch" || exit 1
  printf '%s\n' '{"op":"deliver","seq":3,"delta":2}' | "$project/bin/ledger"
  printf '%s\n' '{"op":"state"}' | "$project/bin/ledger"
)
```

The first response is `{"status":"accepted","seq":3,"cursor":0,"balance":0}`. The state stays at cursor 0 and balance 0 until the missing earlier sequences arrive.

## How it works

- Ruby validates the request before opening storage. It recognizes an identical retry by sequence and delta and returns the current checkpoint. A different delta for a stored sequence is a conflict, even after that event has been applied.
- SQLite stores the first accepted delta for each sequence and one checkpoint. Ruby finds the consecutive keys above the cursor and sums their deltas. A zero delta still advances the cursor. Insertion and checkpoint update commit together under `BEGIN IMMEDIATE`.
- Ruby emits the receipt after SQLite commits. If the process dies between the commit and the receipt, retrying the same event returns `duplicate`. A death before commit allows the retry to return `accepted`. Splitting the insert and checkpoint updates into two commits can strand an event row with a stale checkpoint after a crash.
- A SQLite lock timeout returns `{"error":"busy","retryable":true}` after rolling back any active transaction. The lock wait is configured for 250 ms. Unexpected failures exit nonzero with a diagnostic on stderr.
- Sequences are positive signed 64-bit integers, and each delta is signed 64-bit. Ruby sums with arbitrary precision. SQLite stores the balance as canonical decimal text. The JSON response contains exact integer tokens. JavaScript clients using `Number` can lose precision for values outside the safe-integer range. Use a lossless JSON parser for such values.

An indefinitely missing sequence stalls the checkpoint and lets pending rows accumulate. Applied rows are retained too, so the database grows with the number of unique sequences. That history lets the ledger distinguish identical retries from conflicting deltas after application.

The recovery tests verify process death on one host with one local SQLite database and no external side effects. Power loss and exactly-once delivery across services are outside the tested scope.

## Walkthrough questions

1. What stored fact proves event 3 was received but remains unapplied?
2. Why do the two retries yield different receipts with the same final balance?
3. What changes if the missing sequence never arrives?
