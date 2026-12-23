# How it is tested

The commands that exercise the Shopify ledger, and what each one checks.

## Shopify order and refund ledger

The Shopify path uses a separate SQLite database and leaves the sequence-based
consumer available through `bin/ledger`. Run `bin/shopify-check` for the
black-box Shopify suite and `bin/shopify-demo` for the replay and reconciliation
demo. Both use disposable databases and a local fake Shopify GraphQL server.
They require no Shopify account, credentials, or webhook tunnel.

### Verified against a real Shopify store

The ledger also ran against a Shopify development store with 11 orders. Live `orders/updated` and `refunds/create` webhooks arrived through a temporary tunnel, and `bin/reconcile` filled in the rest. The stored totals matched Shopify exactly: USD collected `422.72`, refunded `104.99`, net `317.73`. Shopify's manual test gateway allows only one capture per authorization, so multiple partial captures are covered by the fake-Admin tests and the fuzzer instead ([details](../VERIFICATION.md#real-shopify-development-store)).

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

See the [Shopify verification runs](../VERIFICATION.md#shopify-verification) and
[recorded demo evidence](../shopify-evidence.jsonl).

Both consumers share one lockfile. CI uses the Ruby version in `.ruby-version` on Ubuntu 22.04.

## Sudden kills and power cuts

`ruby benchmark/shopify_kill.rb 30 32 7` kills the webhook server 30 times while 32
senders are posting. Every webhook that was answered 200 must then be in the ledger
exactly once.

`test/shopify/power_loss_test.rb` simulates a power cut. It records the write-ahead
log while webhooks arrive and orders are recorded, then cuts it at the end of every
frame and at random bytes inside each frame, with and without garbage after the cut.
SQLite reopens each copy, which must hold exactly what some commit left, and at least
everything confirmed before the cut. It relies on the drive honouring flushes, and no
real plug was pulled.

Workers, moves and the webhook server are also killed at chosen moments: before a
commit, just after it, and in the middle of a request to Shopify.

## Randomized crash testing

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

## On a Kubernetes cluster

`bin/kubernetes-demo test` sends orders to Keystone on a real cluster while it replaces and
kills servers, workers and PostgreSQL, then compares the ledger with the simulated Shopify.
GitHub runs it on every push. [Kubernetes](kubernetes.md) says how to run it and what it
found. `bin/shopify-check` covers what can be checked without a cluster: that the dashboard
and alerts only use numbers Keystone reports, that no container has powers it does not
need, and that each program gets long enough to finish when it is told to stop.
