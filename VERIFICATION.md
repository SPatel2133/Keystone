# Verification log

Every recorded run, newest release first. Each section says what was run, on what, and what
it does not show.

## On Kubernetes

MacBook Air, Apple M5 (16 GiB). Colima 0.10.3 gave Docker 4 processors and 6 GB, and kind 0.33.0
ran Kubernetes 1.37.0 on three machines, each a container. PostgreSQL 16 ran in the cluster, and
Shopify is [the simulator](test/kubernetes/shopify_simulator.rb).

- **`bin/kubernetes-demo test` passed seven times.** Seed 1 took 50 orders a second and seeds 2
  to 7 took 40: 40,500 orders in all. 55 containers were killed with SIGKILL. All 48,238
  confirmed webhooks were stored, none of the 10,391 sent during rolling updates failed, nothing was
  parked, and both shops' payments, sales, refunds and net equalled Shopify's every time: 48,639
  payments, $4,637,809.93 net. Reconciliation added 261 payments whose webhooks had been lost on
  purpose. The Mac slept for three minutes in the middle of seed 3, which still passed.
- **Three of them (seeds 4, 5 and 7) also switched off a machine** for two minutes. Its work was running
  on the other one after 73 to 90 s. In seed 4 both workers had been on that machine, so the slowest
  order took 130 s. Copies now spread across machines better, and seeds 5 and 7 took 75 and 52 s.
- **After PostgreSQL was killed,** the longest time without a saved webhook was 12.8, 1.6, 13.9, 22.1, 58.7, 1.7, 1.7 s,
  in order. Kubernetes waits longer before each restart of a container that keeps dying, and seeds 1
  to 5 kept killing the same one. The last two, from the finished version, start with new containers.
- **The first run failed,** and showed a real fault. Two of the three webhook servers refused every
  webhook from the moment PostgreSQL was killed: 11,308 refusals, with 70 webhooks still waiting a
  minute after it was back. The driver's `reset` closes a connection for good when it fails.
  `postgres_outage_test.rb` failed for the server, the worker and the exporter before the fix and
  passes after it.
- **A later run failed one check:** 3 of 1,429 webhooks were refused during the rolling update, one by
  each server that had been connected when the test replaced PostgreSQL. A dead connection only
  shows itself when it is used. The webhook is now saved over a new one, and the check passes.
- **Three runs were thrown away** because the Mac was asleep for most of them, with the lid closed.
  Webhooks that were waiting were delivered after it woke.
- **Tests.** `bin/shopify-check` with PostgreSQL passed 341 runs / 5,883 assertions with no skips in
  63 s, and `bin/check` passed 29 / 483.
- **What this does not show.** One computer, so no real network between the machines, no cloud
  provider and one copy of PostgreSQL. Containers were killed, not the power.

## Scale and recovery, measured

Apple M5 (16 GiB), Ruby 3.4.13, SQLite 3.54.1, PostgreSQL 16.16 on the same Mac, with the
drive flush on. Shopify is the local fake. "Before" is `aba61aa`, measured the same night with
the same scripts, taking turns with the new version. The table with every number is in
[docs/benchmarks.md](docs/benchmarks.md).

- **Webhooks while two workers clear a backlog.** `shopify_ingest.rb 4000 32 2 12000 16`, three
  runs each: 400–453/s before and 1,609–1,635/s after. Before, 224–288 requests per run got a
  retryable 503. After, none did. The workers themselves also finished more: 700–720 orders/s
  before, 1,107–1,148/s after.
- **Webhooks with no workers** did not change: 2,501–2,583/s before, 2,522–2,590/s after.
- **Reconciling 200 orders** at 50 ms per reply, two runs each: 14.6–14.8 s before, 1.99 s with 8
  parallel fetches and 1.34–1.36 s with 16.
- **PostgreSQL**, one worker with 16 fetches: 16.5–16.8 orders/s before, 219–224/s after. A healthy
  shop waited 104 s for another shop's outage before (one run) and 0.42–0.43 s after (two runs).
- **100 connections that send nothing.** One webhook then took 29.7 s before and 4.5 s after, one
  run each. Shopify gives up after 5 s.
- **Requests to Shopify** over a simulated 30 ms round trip: 111 ms each before, 38 ms after,
  because the connection is kept.
- **SIGKILL under load.** `shopify_kill.rb 30 32 7` confirmed 21,257 of 22,217 webhooks before the
  kills. None was lost and none was stored twice. 472 had been stored without a confirmation.
- **Simulated power cuts.** 2,628 cuts, all recovered.
- **Tests.** `bin/shopify-check` with PostgreSQL passed 324 runs / 5,784 assertions with no skips in
  about a minute, and `bin/check` passed 29 / 483. `bin/shopify-fuzz` with seed 20261222 passed 12 × 200 steps,
  3 × 60 with `--processes` and 3 × 120 with `--postgres`.
- **What this does not show.** One Mac, a simulated Shopify and simulated power cuts. No network
  file system, no PostgreSQL on another machine, and no production traffic.

### Found by attacking the finished code

After the changes were combined, a review tried to break them. It found these, all fixed, each with
a test that fails without the fix:

- **A restore over a missing ledger replayed its old log.** With the ledger file gone and its
  `-wal` still there, SQLite applied that log to the restored backup and corrupted it. Leftover
  logs are now set aside.
- **A restore during a single-step fetch could complete a refund nobody had read.** The worker
  closed the ledger while it waited for Shopify, so the restore was allowed, and new deliveries
  reused the ids it had claimed. The ledger now stays open from claim to result.
- **One slow moment took a process out of the writer queue for good** while other writers stayed
  busy. In a test with three heavy writers, 56 of its next 100 webhooks got a 503. It now lines up
  again after a second.
- **One order that Shopify could only answer with an internal error stopped a shop's
  reconciliation.** Such an order now goes to the workers.
- **A delivery that arrived during a slow fetch waited for it,** with three of four slots free.
- **`/healthz` turned green** when one shop's ledger worked, while another's still failed.
- **A backup from an older version was refused.** It is now upgraded as a copy.

Two older gaps were closed as well: a full disk used up a delivery's attempts, and three guards had
no test that failed without them.

## Operations release, on Linux

Branch `devin/1795078530-shopify-operations`, based on `66ab683`. The machine was Linux x86_64 (8 vCPU Intel Xeon, kernel 6.8, 32 GiB) running Ruby 3.4.13, Bundler 4.1.0, SQLite 3.54.1 and the sqlite3 2.10.2 gem. Every database was disposable. The Shopify Admin API was the local synthetic GraphQL server, and no credentials or merchant data were used.

## Baseline before changes

`bin/check` passed 29 tests / 483 assertions, and `bin/shopify-check` passed 20 tests / 153 assertions. The demos and `test/whiteboard` exited 0.

## Final integrated run

The block in "Reproduce the integrated run" ran from a scratch directory whose path contained a space. The project was reached through a symlink with a space in its path. `BUNDLE_GEMFILE` and `RUBYOPT` were unset, and the bundle was frozen in an empty `BUNDLE_PATH`. `bin/shopify-ops-demo` and five repeats of the new operations, resumable-reconciliation and race tests were added to the run.

- `bin/check` passed **29 / 483**, and `bin/shopify-check` passed **37 / 378**. There were zero failures, errors or skips.
- Contention ran five times at 1 / 8 each. Maintenance passed 4 / 38. Seeds 1–10 passed 1 / 430. The Shopify operations, resume and race subset passed five times at 7 / 80 each.
- `bin/demo`, `bin/inventory-demo`, `bin/shopify-demo`, `bin/shopify-ops-demo`, `test/whiteboard`, both evidence commands and both benchmark modes exited 0. The caller ledger seeded with `1:+99` kept the same SHA-256.
- `bin/benchmark --full` on this machine ran 100,000 ordered events at 917 ack/s (p50 0.96 ms, p95 1.59 ms) and 100,000 identical retries at 6,516 ack/s (p50 0.13 ms). It closed a 10,000-event gap in 80 ms. Through the CLI with interpreter startup, p50 was 189 ms. Storage was 8.89 bytes per event. `benchmark/results.json` is still the macOS sample cited in the README.
- Hosted CI (`verify.yml`, Ubuntu 22.04) passed on PR #1. The workflow now also runs `bin/shopify-ops-demo`.

## Crash, retry and concurrency outcomes

- **Killed reconciliation.** A child reconciler was sent SIGKILL while it waited on page 2. The run stayed `running` with page 1 and its cursor durable. The next `bin/reconcile` resumed at that cursor, finished the window, then ran a fresh window. Totals were exact, and no transaction was duplicated.
- **Expired cursor.** When the first request with a saved cursor failed, the cursor was cleared and the next attempt rescanned from page one. Replayed pages were idempotent.
- **Concurrent reconcilers.** A second process ran to completion while the first was blocked mid-fetch. It resumed the same open run, then scanned a fresh window. The first process then finished without moving the checkpoint backwards. Both runs ended `completed` with two transactions.
- **Operator retry racing a worker.** An operator requeue happened during a failing Admin fetch. The worker's attempt-count guard discarded its stale failure update, so the delivery was neither parked nor double-counted (attempts 1, requeues 1).
- **Poison delivery.** After `max_attempts` the delivery was parked, and deliveries for other orders were still processed. Processed deliveries refuse `retry`.
- **Admin retries.** HTTP 429/5xx, `THROTTLED` and connection failures were retried within `api_attempts`, with `Retry-After` capped at 2 s. Permanent 4xx, malformed JSON and other GraphQL errors made exactly one request.
- **Migrations.** Legacy databases from each known version upgraded in one transaction. A forced failure on the final statement rolled back to the prior version, and the next open completed the upgrade. Pre-upgrade transactions report provenance `unknown`.

## Measured boundary: parked history

`ruby benchmark/shopify_operations.rb 50000` filled one shop's inbox with 50,000 parked rows, 50,000 processed rows and 1 eligible delivery.

| Query | Plan | Mean |
| --- | --- | --- |
| Worker selection with `inbox_eligible` partial index | index scan of unfinished, unparked rows | 0.02 ms |
| Same query through the older `inbox_ready` index | range search plus temporary B-tree sort | 5.9 ms |
| Full `bin/shopify-status` report for the shop | | 37 ms |

Without the partial index, worker selection cost grew with parked history. That finding is why the worker names its indexes: SQLite's planner chose `inbox_ready` without statistics. Selection now goes shop by shop; see [five changes, measured](#five-changes-measured).

## Concurrent workers

`bin/shopify-worker --drain` was run by 1, 2, 4 and 8 processes over 200 deliveries for 200 orders.

- **Before claims (found defect).** With an instant fake Admin API, totals were exact, but Admin fetches were 200, 314, 456 and 614. Workers raced on the same oldest row, and the loser's fetch was discarded. Wall time stayed about 0.8–1.1 s, so the extra workers gained nothing.
- **Before raising the worker's busy timeout (found defect).** Once claims added a write per selection, 4 and 8 workers sometimes hit `SQLite3::BusyException` at the 250 ms timeout. One worker stopped with `storage_error`, or a delivery was deferred 2 s after a wasted fetch. Raising the worker's timeout to 5 s fixed it. Three repeated runs at each worker count then succeeded with 200 fetches and net CAD 200.00.
- **After.** `ruby benchmark/shopify_drain.rb 200 50` uses a fake Admin API that answers in 50 ms.

| Workers | Admin fetches | Seconds | Deliveries/s |
| --- | --- | --- | --- |
| 1 | 200 | 11.14 | 17.9 |
| 2 | 200 | 5.61 | 35.6 |
| 4 | 200 | 2.92 | 68.5 |
| 8 | 200 | 1.63 | 122.8 |

`test/shopify/drain_test.rb` checks the following:
- Four concurrent drains over 40 deliveries apply each delivery once with exactly 40 fetches, and no claim is left over.
- A worker started mid-fetch finds nothing to claim.
- `--limit` and the exit codes behave as documented.
- The existing worker kill tests at both seams still recover immediately, because a dead claimant's claim is taken over.

## Webhook ingest under contention

`ruby benchmark/shopify_ingest.rb 400 8 W` sends 400 signed webhooks from 8 threads. A sender retries any non-200 response, as Shopify does. Meanwhile W `--drain` loops run against the same file.

| Drain workers | 200 | 503 `storage_busy` | Ack/s | p50 ms | p95 ms | Max ms |
| --- | --- | --- | --- | --- | --- | --- |
| 0 | 400 | 7 | 152.4 | 15.2 | 23.0 | 1,787 |
| 4 | 400 | 6 | 109.1 | 28.4 | 118.2 | 1,535 |

Every delivery was stored exactly once and processed, giving 400 transactions and net CAD 400.00. About 1.5–1.75% of attempts hit the webhook's 250 ms lock wait and got a retryable 503. That happened even with no workers running, so the senders were contending with each other under FULL synchronous commits. The slowest acknowledgment stayed well under Shopify's 5 s delivery timeout. A higher webhook ingest rate would need WAL mode or a server database. WAL was not adopted here because the documented durability and benchmark settings assume rollback-journal mode.

## Webhook group commit

The SQLite inbox now commits waiting deliveries as a group, and every ledger connection sets `PRAGMA fullfsync = ON`. macOS `fsync` can leave data in the drive cache; this setting flushes it. It has no effect on Linux.

Measured on an Apple M5 (16 GiB, Ruby 3.4.13, SQLite 3.54.1) with `ruby benchmark/shopify_ingest.rb N 32 W`. **Both rows use `fullfsync`**, so they compare one commit per delivery with group commit at the same durability. Without the full flush, the old code reached about 1,840 ack/s with 8 senders on this machine, but an acknowledged delivery could still be in the drive cache.

| 32 senders | Drain workers | Ack/s | p50 ms | p95 ms | 503s |
| --- | --- | --- | --- | --- | --- |
| One commit per delivery (3 × 200) | 0 | 72–74 | 432–439 | 463–475 | 0 |
| Group commit (3 × 2,000) | 0 | 1,496–1,529 | 20–21 | 23–25 | 0 |
| One commit per delivery (2 × 100) | 2 | 39–56 | 358–411 | 966–1,207 | 2–3 |
| Group commit (2 × 400) | 2 | 110–181 | 23–46 | 327–348 | 64–288 |

- **Why the group pauses:** the sqlite3 gem holds Ruby's global lock during a commit. In 30 commits (360 ms) another thread ran once. Without a short pause to collect requests, no group formed and throughput stayed at 73–76 ack/s.
- **Low traffic:** a single sender gets no benefit (about 64 ack/s, p50 15 ms).
- **Cost:** when workers hold the write lock past 250 ms, the whole group gets a retryable 503, so there are more of them. Raising the wait to 1 s did not reduce them reliably and lengthened the slowest acknowledgments, so it stays at 250 ms.

**Killing the server under load.** `ruby benchmark/shopify_kill.rb 30 32 7` sent SIGKILL to the webhook server 30 times while 32 senders were posting. All 11,361 acknowledged deliveries were stored. Of 960 interrupted requests, 95 had been stored without an acknowledgment, and resending them created no duplicates. All 12,321 deliveries were stored once and processed, and totals were exact. SIGKILL does not simulate power loss.

## Five changes, measured

Apple M5 (16 GiB), Ruby 3.4.13, SQLite 3.54.1. "Before" is the previous release with `fullfsync` turned on, so both sides give the same durability. The Admin API is the local fake.

| Change | Measured with | Before | After |
| --- | --- | --- | --- |
| Index on `(shop, order_id)` | Finding an order's other deliveries with 300,000 stored | 15 ms, growing with history | 0.02 ms, flat |
| Write-ahead log, flushed every commit | One durable commit | 12.5 ms | 3.8 ms |
| The same, with group commit | `shopify_ingest.rb 1000 32 0`, three runs | 72–74 ack/s, p95 463–475 ms | 2,464–2,512 ack/s, p95 14–16 ms |
| Shops take turns with one index seek each | Claiming one delivery with 5,000 shops waiting | 31 ms (first version of this change) | 0.02 ms, flat |
| Parallel fetches in one worker | `shopify_drain.rb 200 50 1 sqlite 16 1`, two runs after | 12.1 deliveries/s | 202–207 deliveries/s, still 200 fetches |
| Shops take turns, with a slot limit | `shopify_isolation.rb 20 40 16`: 20 deliveries for a shop that times out, then 40 for a healthy one | Healthy shop done in 107.6 s | 0.42–0.43 s, two runs |
| Simulated power loss | `SHOPIFY_POWER_LOSS_ORDERS=60`, `power_loss_test.rb` | Not tested | 2,628 cuts, all recovered |

- **A trap in write-ahead logging.** This SQLite build defaults log mode to `synchronous = NORMAL`, which does not flush each commit. A commit then took 0.18 ms and could be lost after its webhook was acknowledged. Every connection now asks for `FULL`, including databases attached by a shop move, and a test checks the setting.
- **Why the healthy shop waited so long before.** Deliveries were taken strictly by age, so the failing shop's older deliveries were picked again each time their backoff ended.
- **What the power-loss test assumes.** It cuts the log at each frame boundary and at random bytes inside each frame, with and without garbage after the cut. Each cut must give exactly the state after some commit. It relies on the disk honouring flushes, and it does not cover damage to the main file during a checkpoint.
- **With two workers running,** `shopify_ingest.rb 400 32 2` acknowledged 201–256/s, against 39–56/s before. Between 64 and 96 requests got a retryable 503, because a locked database fails a whole group. Writers still take turns, so this is the next bottleneck.
- **SIGKILL under load.** `shopify_kill.rb 30 32 7` acknowledged 20,496 of 21,456 deliveries before the kills. None was lost, 304 had been stored without an acknowledgment, and resending created no duplicates.
- **Not run here.** PostgreSQL gained the same index and nothing else. Its tests did not run on this machine.

Tests: every file in `test/shopify` passed, 136 runs / 2,210 assertions, with 21 PostgreSQL tests skipped, and `bin/check` passed 29 / 483. `bin/shopify-fuzz` gained a parallel `drain` operation. On the final code, seeds 950000 (5 × 200) and 960000 (3 × 60 with `--processes`) had 0 failures.

## Edge cases, fleet commands and setup

`test/shopify/operations_edge_test.rb` covers four edge cases:
- **Large and fractional amounts:** a 20-digit CAD sale, and BHD amounts with three and six decimal places, gave identical exact totals in summary, status and both audit modes.
- **Cross-shop isolation:** the delivery ID `shared` was reused by two shops. Listing, retry refusal, status, audit and parking each stayed within their shop.
- **Repeated page cursor:** a page whose next cursor repeats the current one fails the run, and the run is not saved past the last good page. It resumes once the API is fixed.
- **Corrupt currency:** a row with an invalid currency no longer makes `bin/shopify-audit` exit 1. The audit lists the row and reports `totals_error` (found defect).

`test/shopify/fleet_test.rb` checks two commands:
- `bin/reconcile --all` exits 1 when one shop's API returns HTTP 500. It still completes the healthy shop.
- `bin/shopify-status --prometheus` emits integer samples only, includes no money, and filters by shop.

`bin/setup` passed from a checkout path with a space and with `RUBYOPT=-w BUNDLE_GEMFILE=/nonexistent` in the caller's environment. Without Ruby on `PATH`, it exited 1 with an install hint.

## Online backup under writers

Five `bin/shopify-backup` copies were taken in sequence while 4 `--drain` workers processed 300 deliveries against a fake Admin API that answers in 10 ms. The copies captured 0, 11, 43, 73 and 105 processed deliveries. Each copy had exactly as many transactions as processed deliveries, and each passed `PRAGMA integrity_check`. `test/shopify/backup_test.rb` repeats this with 3 workers. It also checks that the command refuses to overwrite an existing file, rejects bad usage, and leaves no partial file.

## Long-running worker

`bin/shopify-worker --watch` processed a delivery that arrived after it started. On SIGTERM it exited 0 with `{"processed":1,"retry":0,"parked":0,"status":"stopped"}`. The test is `test_watch_processes_new_deliveries_and_stops_cleanly_on_sigterm`. Final local counts at this point: `bin/check` 29 / 483 and `bin/shopify-check` 50 / 620, with no failures, errors or skips.

## Same-order coalescing

`test_one_fetch_completes_earlier_deliveries_for_the_order_but_not_later_ones` sends three deliveries for one order and injects a fourth while the first fetch is in flight. The result was 2 Admin fetches, all 4 deliveries processed, and the exact final totals. The existing `test_duplicate_reversed_deliveries_and_shop_currency_isolation` now expects 2 fetches for 4 deliveries across two shops, down from 4. Cross-shop deliveries are never coalesced.

### Coalescing under a burst

`ruby benchmark/shopify_drain.rb 100 50 3` sends 100 orders × 3 interleaved updates (300 deliveries) with 50 ms of fake Admin latency. The "before" row ran the worker from `2bc8976`, before coalescing.

| Workers | Admin fetches before → after | Seconds before → after | Deliveries/s before → after |
| --- | --- | --- | --- |
| 1 | 300 → 100 | 17.23 → 5.96 | 17.4 → 50.3 |
| 2 | 300 → 101 | 8.70 → 3.14 | 34.5 → 95.5 |
| 4 | 300 → 103 | 4.64 → 1.69 | 64.6 → 177.5 |
| 8 | 300 → 106 | 2.35 → 1.13 | 127.7 → 266.1 |

All runs completed 300 of 300 deliveries with net CAD 100.00. With several workers, a few fetches are wasted. Claims are per delivery, so two workers can fetch the same order at once. The second worker's recheck then finds its delivery already completed and discards the result. These extra fetches cost no correctness.

## Randomized crash testing (bin/shopify-fuzz)

| Run | Operations | Failures | Time |
| --- | --- | --- | --- |
| `bin/shopify-fuzz --seed 100000 --runs 2000 --steps 300` | 600,000 | 0 | 3,114 s (51 min 54 s wall), max RSS 227 MB |
| `--seed 1000 --runs 100 --steps 300` | 30,000 | 0 | 150 s |
| CI fixed seeds: 25 × 200 in process, 3 × 60 with `--processes` | 5,180 | 0 | about 30 s |

The 2,000-run campaign included 19,940 crashes before commit and 20,338 after commit. It also included 20,090 claims left by dead workers, 40,469 Admin faults, 20,161 reconciliation runs with a failing page, 6,799 backups checked against the oracle, and 6,656 maintenance runs.

- **Oracle check:** a planted wrong stored amount is reported, and the operation list is shrunk until the planted operation is last.
- **Harness issue found and fixed:** with `--processes`, a SIGKILLed worker can leave a hot rollback journal. A `readonly: true` reader then raises `SQLite3::ReadOnlyException`. The checker now uses a writable connection.
- **No ledger bug was found.**

## Payment domain

`test/shopify/payment_domain_test.rb` adds 7 tests. With them, `bin/check` passes 29 runs / 483 assertions and `bin/shopify-check` passes 66 runs / 732 assertions, with no failures.

Mutation check of the extended fuzzer (5 runs × 200 steps, seed 1):

| Mutant | Result |
| --- | --- |
| Count `PENDING` payments as money | Caught; shrunk to 1 operation |
| Statuses never update | Caught at settle; shrunk to 3 operations |
| Remove the stale-read guard | Not caught. It only causes retries, not wrong data. |
| Overwrite presentment money on every fetch | Not caught, as expected: it changes nothing |

## PostgreSQL workers

Locally against Docker `postgres:16-alpine`, `test/shopify/postgres_test.rb` passes 4 runs / 69 assertions:
- Four workers with different machine IDs drain 40 deliveries with 50 ms Admin latency. That takes exactly 40 Admin fetches, and the total is `830.00`.
- Workers SIGKILLed before and after commit leave exactly one payment.
- Admin 500s back off and then park the delivery.

Hosted CI ran it against the `postgres:16` service container: `bin/shopify-check` passed 70 runs / 801 assertions with 0 skips.

## Shop routing and moves

`test/shopify/shop_routing_test.rb` passes 8 tests. With them, `bin/shopify-check` passes 78 runs / 880 assertions (with PostgreSQL).

The fuzzer's `move_shop` operation crashes after the copy or after the switch. In a 30 runs × 200 steps run (seed 1, including 174 moves) it found two bugs. A regression test was written before each fix:
1. Cleanup refused, forever, a stale orphan copy left by a crash after the copy.
2. A worker draining a database that a shop had left processed the stale copy's deliveries.

After the fixes, the same run had 0 failures in 27 s.

## Fuzzing the PostgreSQL worker

| Run | Operations | Failures | Time |
| --- | --- | --- | --- |
| `bin/shopify-fuzz --postgres --seed 300000 --runs 500 --steps 300` | 150,000 | 0 | 330.8 s |
| `--postgres --processes --seed 100 --runs 20 --steps 150` (52 concurrent multi-machine drains, 72 workers SIGKILLed mid-fetch) | 3,000 | 0 | 42.8 s |
| `--postgres --seed 400000 --runs 500 --steps 300`, after reconciliation was ported (7,522 reconciles, 4,492 with a failing page) | 150,000 | 0 | 585.7 s |

## Full-feature SQLite campaign

`bin/shopify-fuzz --seed 500000 --runs 1000 --steps 300` was run at the hardening head. Its operations include shop moves, crashing at either seam (9,022), real Admin read timeouts, every payment kind and status, stale Admin reads (9,205) and reconciliation runs with a failing page (9,079). It performed 300,000 operations with 0 failures in 1,841.5 s (30 min 42 s wall), with a max RSS of 188 MB.

`bin/shopify-fuzz --processes --seed 600000 --runs 100 --steps 300` performed 30,000 operations with 0 failures in 366.9 s. They included 554 rounds of 2–4 concurrent `--drain` processes, 594 workers SIGKILLed mid-fetch and 913 shop moves.

`bin/shopify-fuzz --postgres --processes --seed 700000 --runs 100 --steps 300` performed 30,000 operations with 0 failures in 498.0 s. They included 588 rounds of concurrent multi-machine `bin/shopify-pg-worker --drain` processes, 567 workers SIGKILLed mid-fetch and 1,433 reconciliations.

## Fresh-clone run of the hardening branch

A script was run against a fresh clone of `devin/1795087967-shopify-hardening` (3f5bb2d) in a path that contains a space. It ran `bin/check`, `bin/shopify-check` (with the PostgreSQL tests skipped, since no URL was set), repeated race tests, `bin/setup`, every demo (including the new ops-demo step 9), the whiteboard, both benchmark modes, both evidence commands, and the drain and ingest benchmarks. Afterwards the caller's ledger SHA was unchanged, and the script exited with `FINAL_EXIT=0`.

The first attempt failed in `bin/shopify-demo --evidence`, with `Errno::EISDIR` on the new `test/support/shopify_fuzz/` directory. The evidence digest now covers nested source files and skips directories, and CI now runs that command too.

## Found in review (PostgreSQL)

Each bug got a regression test, which failed before its fix:
- **`PG::UniqueViolation`** when two PostgreSQL workers apply the same order concurrently. Inserts are now `ON CONFLICT DO NOTHING RETURNING 1`, followed by a comparison with the winner's row.
- **NULL `last_attempt_at`** on PostgreSQL completion.

- **Operator retry overwritten by a stale failure.** On PostgreSQL, a failure that started before an operator retry parked the requeued delivery, because the worker lacked SQLite's attempts guard. `test_operator_retry_during_a_failing_fetch_is_not_overwritten_on_postgres` reported `parked` before the fix. Now the stale failure is dropped, the worker releases its lease and takes the next claim, which matches the SQLite worker; afterwards `bin/shopify-check` passed 90 runs / 952 assertions.

Afterwards, `bin/shopify-check` passed 88 runs / 948 assertions, and `--postgres --processes --seed 21 --runs 10 --steps 150` had 0 failures.

## Found by fuzzer (PostgreSQL deadlock)

The PostgreSQL fuzzer now runs two workers at once on separate connections on every third worker step. With that change, `--postgres --seed 31 --runs 20 --steps 200` hung.

`test_concurrent_workers_on_the_same_orders_never_deadlock` uses 4 threads on 20 orders × 3 deliveries. It raised `PG::TRDeadlockDetected` in 3 of 3 runs before the fix. Completion locked only its own inbox row, then updated the other same-order rows. It now locks every same-order row up to the fence in ID order first.

As a mutation check, I reverted only the lock-ordering fix and ran seeds 31–50 (200 steps each) one by one. 11 of the 20 failed with `concurrent worker raised PG::TRDeadlockDetected`, each within 1–2.3 s, and the fix was then restored. The original campaign "hang" was shrinking working through many failing runs. Runs are now also bounded by `SHOPIFY_FUZZ_RUN_TIMEOUT` (default 120 s).

A longer campaign after the fix, `--postgres --seed 800000 --runs 300 --steps 300` with concurrent workers, performed 90,000 operations with 0 failures in 666.9 s.

After the fix, the test passed 3 of 3 runs, the seed-31 campaign had 0 failures in 31.3 s, and `bin/shopify-check` passed 89 runs / 950 assertions.

## Drain throughput: SQLite and PostgreSQL

`ruby benchmark/shopify_drain.rb ORDERS 50 UPDATES [sqlite|postgres]` uses a fake Admin API that adds 50 ms of latency. Local Docker `postgres:16-alpine` was used, and a fuzz campaign was running on the same machine at the time.

| Backend, deliveries | 1 worker | 2 workers | 4 workers | 8 workers | Admin fetches (1/2/4/8 workers) |
| --- | --- | --- | --- | --- | --- |
| SQLite, 200 orders × 1 update | 17.2/s | 33.3/s | 57.6/s | 115.9/s | 200 / 200 / 200 / 200 |
| PostgreSQL, 200 orders × 1 update | 17.6/s | 34.5/s | 65.1/s | 117.5/s | 200 / 200 / 200 / 200 |
| PostgreSQL, 100 orders × 3 updates (coalescing) | 50.8/s | 99.2/s | 171.3/s | 278.3/s | 100 / 100 / 102 / 108 |

Every run completed all deliveries with the exact expected net. Throughput is limited by Admin latency, not by the database.

## Real Shopify development store

Run on 2026-11-19 against a Shopify development store through a custom app (Admin API `2026-10`). The token and webhook secret stayed in a local config outside the repository.

- **Reconciliation:** 8 orders with 13 transactions: 5 sales, 4 authorizations (2 captured, one of them partially; 1 voided; 1 left open) and 2 refunds (partial and full). `bin/reconcile` stored 9 money-moving transactions. Totals matched Shopify's transactions exactly: USD collected `290.23`, refunded `94.99`, net `195.24`. A second run changed nothing.
- **Live webhooks:** `orders/updated` and `refunds/create` subscriptions pointed at `bin/shopify-webhook` through a temporary Cloudflare quick tunnel. Shopify signed requests with the app's client secret, and HMAC verification accepted them. 6 deliveries for 3 new orders (sale, authorization then full capture, sale then partial refund) were processed on the first attempt with no failures. Those orders' totals equal their payments. Afterwards 11 orders matched Shopify exactly: collected `422.72`, refunded `104.99`, net `317.73`, with 4 transactions sourced from webhooks.
- **Limit of the test store:** Shopify's manual payment gateway accepts only one capture per authorization, so multiple partial captures could not be produced on a real store. They are covered by the fake-Admin tests.

## Not run

Multi-host workers were not run. Operational logs were checked for shape only. No log shipping or alerting was configured.

# Local verification on Ruby 3.4

The baseline was GitHub commit `b648d7c`. The project directory initially belonged to an unrelated, uncommitted parent workspace. Its files matched a fresh clone of the published project. The project now has its own checkout and forward-only local branch, `codex/recovery-verification`. The published runtime migration already pinned Ruby 3.4.13 and supplied a lockfile for macOS ARM and Linux x86-64 GNU.

## Baseline

From a new directory with `BUNDLE_GEMFILE` and `RUBYOPT` unset, ran `"$project/bin/check"` (22 tests, 300 assertions), `"$project/bin/shopify-check"` (20 tests, 153 assertions), `"$project/bin/demo"`, `"$project/bin/inventory-demo"`, and `"$project/bin/shopify-demo"`. All passed. There were zero failures, errors, or skips. Both ledger crash seams produced signal 9 with empty stdout; inventory closed at 25 units and the Shopify demo closed at CAD 75.00.

## Reproduce the integrated run

Start in the project checkout with the Ruby in `.ruby-version` active. All databases below are disposable. Copying the three dependency input files makes the clean installation independent of checkout-local Bundler configuration.

```sh
set -eu
project="$PWD"
scratch="$(mktemp -d)"
unset RUBYOPT BUNDLE_GEMFILE
export BUNDLE_FROZEN=true BUNDLE_PATH="$scratch/bundle" BUNDLE_APP_CONFIG="$scratch/bundle-config"
mkdir "$scratch/setup" "$scratch/caller"
cp Gemfile Gemfile.lock .ruby-version "$scratch/setup/"
(cd "$scratch/setup" && bundle install && bundle check)
cd "$scratch/caller"
printf '%s\n' '{"op":"deliver","seq":1,"delta":99}' | "$project/bin/ledger"
shasum -a 256 ledger.sqlite3 > "$scratch/caller.sha"
"$project/bin/check"
"$project/bin/shopify-check"
for repeat in 1 2 3 4 5; do "$project/bin/check" -n /concurrent_delivery/; done
"$project/bin/check" -n /MaintenanceTest/
"$project/bin/check" -n /seeded_delivery/
LEDGER_SEEDS=1,2,3,4,5,6,7,8,9,10 "$project/bin/check" -n /seeded_delivery/
"$project/bin/demo"
"$project/bin/inventory-demo"
"$project/bin/shopify-demo"
"$project/test/whiteboard"
"$project/bin/benchmark" --smoke > "$scratch/smoke.json"
"$project/bin/benchmark" --full > "$scratch/full.json"
"$project/bin/demo" --evidence > "$scratch/evidence.jsonl"
"$project/bin/shopify-demo" --evidence > "$scratch/shopify-evidence.jsonl"
shasum -a 256 -c "$scratch/caller.sha"
```

## Results and failure log

- Clean frozen install on macOS arm64 loaded Ruby 3.4.13, Bundler 4.1.0, SQLite 3.54.1, sqlite3 gem 2.10.2 (native arm64-darwin), Minitest 5.27.0, WEBrick 1.9.2, BigDecimal 4.1.3 and Base64 0.3.0. The verified Ruby executable was `/opt/homebrew/Cellar/ruby@3.4/3.4.13/bin/ruby`. The lockfile also includes x86_64-linux-gnu. Ubuntu 22.04 x64 is configured; its [Ruby build artifact](https://github.com/ruby/ruby-builder/releases/download/ruby-3.4.13/ruby-3.4.13-ubuntu-22.04-x64.tar.gz) was available. Hosted execution for the local commit is unrun.
- Final integrated workflow on macOS: original and extended suite **29 tests / 483 assertions**; Shopify **20 / 153**. Zero failures, errors, or skips. The workflow shell body was extracted from YAML, syntax-checked with Bash, and executed with the clean bundle. Actionlint 1.7.12 also validated the workflow.
- Five focused contention runs passed (1 test / 8 assertions each). Every reservation forced five real busy receipts with no partial write. Default randomized seeds passed 1 / 129; seeds 1–10 passed 1 / 430. Maintenance passed 4 / 38. These focused counts repeat coverage included in the integrated suites.
- `bin/demo`, `bin/inventory-demo`, `bin/shopify-demo`, `test/whiteboard`, both evidence commands, and both benchmark modes passed. A real scratch caller ledger seeded with `1:+99` had the same SHA-256 before and after. The demo and benchmark commands also completed from a caller directory with spaces in the checkout path.
- **Harness defect during development.** `bin/check -n /concurrent_delivery/` initially produced EACCES instead of a receipt when the executable path contained a space. Passing an explicit executable/argv pair to Open3 fixed invocation. The five repeated checks above passed.
- **Deliberate transaction failure.** `test/whiteboard` creates its own broken project copy. Its rollback assertion expected rows 1 and 3 but observed 1, 2 and 3 with checkpoint `(1,"5")`. Replay returned duplicate with balance 5. The intact executable passed the identical assertion; replay was accepted with balance 6. [Design decisions](docs/decisions.md)
- **Deliberate history loss.** `bin/check -n /pruning_an_applied_row/` deletes applied identity `1:+10` only in a scratch fixture. Submitting `1:-99` then returns accepted and retains the stale balance 10. The maintenance implementation retains every row; matching and conflicting retries survived VACUUM unchanged.
- **Ranked follow-up checks.** (1) False acknowledgment after simultaneous replay: after losing the receipt for `2:-1`, race two matching senders against `2:-9`. Five independent trials returned two duplicates and one conflict, and separate SQLite reads retained balance 6. (2) Integer overflow on gap closure: with 1 and 3 both at INT64_MAX, deliver `2:+1` at both seams. Final balance was exactly 18,446,744,073,709,551,615. (3) Measurement and setup: the public CLI benchmark includes interpreter startup, full duplicate replay preserves 100,000 identities, and installation from an empty bundle succeeded. These probes found no additional production defect.
- The local gem was built from an explicit four-file allowlist, installed in an empty GEM_HOME with the locked sqlite3 gem, and invoked from an unrelated directory. Actual receipts were accepted/accepted/accepted/duplicate/conflict with a final balance of 6. The gem was not published. PostgreSQL implementation and backend equivalence checks are unrun.

## Reproduce the isolated gem install

After the clean bundle installation above, run:

```sh
cd "$project"
gem build sequence-ledger.gemspec --output "$scratch/sequence-ledger.gem"
export GEM_HOME="$scratch/gem-home" GEM_PATH="$scratch/gem-home"
gem install --local "$BUNDLE_PATH"/ruby/3.4.0/cache/sqlite3-*.gem "$scratch/sequence-ledger.gem" --no-document
gem contents sequence-ledger
mkdir "$scratch/gem-caller"
cd "$scratch/gem-caller"
printf '%s\n' '{"op":"deliver","seq":1,"delta":5}' | "$GEM_HOME/bin/sequence-ledger"
```

# Historical verification on Ruby 2.6

The earlier release passed on macOS arm64 with Ruby 2.6.10, RubyGems 3.0.3.1, Bundler 1.17.2, sqlite3 gem 1.3.13, SQLite 3.51.0, Minitest 5.11.3, and Python 3.9.6.

## Setup and local checks

`bundle check` passed with the available system gems. In a separate project copy with an empty bundle directory, `bundle install --local --deployment --path vendor/bundle` installed the two locked gem archives from `vendor/cache`, including the native SQLite extension. The loaded gems resolved to that local bundle. A full run with those dependencies also passed all 15 tests and 221 assertions. The subsequent Shopify release check below also installed the locked gems directly from RubyGems.

The following release commands were run from a fresh, unrelated directory, with `BUNDLE_GEMFILE` and `RUBYOPT` unset for each executable. Set `project` from the project directory first.

```sh
project="$PWD"
cd "$(mktemp -d)"
env -u BUNDLE_GEMFILE -u RUBYOPT "$project/bin/check"
env -u BUNDLE_GEMFILE -u RUBYOPT "$project/bin/check" --name test_before_commit
env -u BUNDLE_GEMFILE -u RUBYOPT "$project/bin/check" --name test_after_commit_before_ack
env -u BUNDLE_GEMFILE -u RUBYOPT "$project/bin/demo"
env -u BUNDLE_GEMFILE -u RUBYOPT "$project/bin/demo" --evidence > evidence.jsonl
```

- The full suite passed 15 tests and 221 assertions with zero failures, errors, or skips. It covers all six permutations against an independent prefix oracle and verifies busy responses, unchanged storage, and a successful retry with both an independent writer and an independent reader.
- Each isolated crash test passed six assertions. Both children died by SIGKILL (signal 9) and wrote zero stdout bytes. Before the pre-commit retry, SQLite held rows `(1,5), (3,2)` and checkpoint `(1,"5")`. The retry returned `{"status":"accepted","seq":2,"cursor":3,"balance":6}`.
- Before the post-commit retry, SQLite held rows `(1,5), (2,-1), (3,2)` and checkpoint `(3,"6")`. The retry returned `{"status":"duplicate","seq":2,"cursor":3,"balance":6}`. Both cases then rejected a conflicting delta for sequence 3 and preserved the stored rows and checkpoint.
- The demo completed in about 1.5 seconds. The oracle and ledger both calculated 6 for the 1, 3, 2 feed. The naive last-seen rule calculated 7. The demo and evidence command left the fresh invocation directory free of ledger files. A separate demo run preserved a pre-existing caller file named `ledger.sqlite3` byte for byte. [Machine-generated evidence](evidence.jsonl)
- In two other unrelated directories, the absolute production and hook entry paths produced independent databases. A direct SQL read showed only `(3,2)` in the first and only `(1,5)` in the second.

## Independent release checks

- The Python block from `final2.md` was copied unchanged to a temporary `embedded_acceptance.py`. The command `python3 -E "$release_check/embedded_acceptance.py" "$project/test/support/ledger-with-hooks"` reported `before_commit passed` and `after_commit_before_ack passed`.
- The historical `November project selection/acceptance.py` matched SHA-256 `4e0adc82ed78df738a2305d907aaf00d98a75416a325971aaed392e02ae6af3d`. The unchanged script passed `python3 -E "$historical" K4 "$project/test/support/ledger-with-hooks"` with exit 0. Its post-commit replay returned `duplicate` at cursor 3, balance 6.

## Failures corrected during the build

- The first standalone checkpoint probe expected the old pair `[1,"5"]` after the pre-commit kill. It got a SQLite connection object because the gem constructor returns the connection even with a block. Capturing the query result inside the block fixed the probe. Both seams passed in `bin/check --name test_actual_process_harness` and in the full suite.
- `bin/check --name test_valid_escaped_string_and_json_whitespace` expected a state response, but Ruby split the executable path at the space in the parent directory and raised `EACCES`. Passing an explicit executable and argument zero to the process launcher fixed it. The focused test and full suite passed on rerun.
- `bundle install --local` attempted to create a lock in the protected system gem directory. The local deployment install above used a writable, empty bundle directory and passed without modifying system gems.

## Shopify verification

The release check downloaded both locked gems from RubyGems into a fresh project
copy with `BUNDLE_FROZEN=true bundle install --deployment`. It built the native
SQLite extension and ran
the commands from the workflow's test step on macOS arm64 with Ruby 2.6.10,
Bundler 1.17.2, sqlite3 1.3.13, and SQLite 3.51.0.

Set `project="$PWD"` from the project root to rerun the checks from a fresh
working directory.

```sh
project="$PWD"
cd "$(mktemp -d)"
env -u BUNDLE_GEMFILE -u RUBYOPT "$project/bin/check"
env -u BUNDLE_GEMFILE -u RUBYOPT "$project/bin/shopify-check"
env -u BUNDLE_GEMFILE -u RUBYOPT "$project/bin/shopify-demo"
for check in test_before_commit test_after_commit test_lost_webhook_ack \
  test_reconciliation_retry test_missed_webhook \
  test_reconciliation_preserves_newer_checkpoint_written_during_fetch; do
  env -u BUNDLE_GEMFILE -u RUBYOPT "$project/bin/shopify-check" --name "$check"
done
env -u BUNDLE_GEMFILE -u RUBYOPT "$project/bin/shopify-demo" --evidence > shopify-evidence.jsonl
```

- The original suite passed 15 tests and 221 assertions. The Shopify suite passed 20 tests and 153 assertions. Both had zero failures, errors, or skips.
- Both worker crash children died with signal 9 and zero stdout bytes. Each isolated run passed five assertions. Before the pre-commit restart, SQLite held only the sale and the refund delivery was pending. Before the post-commit restart, SQLite held one refund and marked the delivery processed. The first restart processed the refund. The second restart was idle. Both reported CAD 100.00 collected, CAD 25.00 refunded, and CAD 75.00 net.
- The lost acknowledgment replay returned HTTP 200 and left one inbox row. Reconciliation repaired the missed refund from CAD 100.00 to CAD 75.00 net. A simulated page-two HTTP 503 kept the old checkpoint, and a retry revisited page one without duplicating a payment. An isolated checkpoint race test preserved the newer checkpoint.
- The [machine-generated trace](shopify-evidence.jsonl) captures the durable rows, worker exits, summaries, webhook retry, and reconciliation requests. The demo and evidence command left the scratch working directory free of ledger files.

The first sandboxed demo failed to bind a localhost TCP socket. Localhost
execution succeeded with approval. The first integrated payment demo then
expected a processed sale but returned retry because SQLite received the
formatted amount as a BLOB. A direct `SELECT typeof(?)` reproduced the binding
issue. The signed webhook tests also exposed SQLite BLOB bindings for binary
HTTP metadata. Both fixes normalize the affected values to UTF-8 before binding.
The demo and focused tests passed on rerun.

The [pull-request workflow](.github/workflows/verify.yml) passed local YAML
parsing and Bash syntax checks. Its test step ran locally. The Ubuntu runner
and GitHub Actions were unavailable for this local-only release check.

### Ranked audit results

1. **Missed payments and incorrect totals.** A failed first reconciliation shifted its lower bound on retry and skipped an eligible refund. The first window now survives retries. A foreign database containing duplicate rows previously reported twice the payment. The CLI now rejects incompatible application tables and upgrades the known earlier schema.
2. **Currency and delivery identity.** The earlier parser accepted a fictitious currency. The worker now defers that delivery. For existing affected rows, the summary exits with a diagnostic. Reconciliation repairs the currency only when the authoritative transaction matches the recorded shop, transaction, order, kind, and amount. A conflicting delivery ID previously received HTTP 200. It now receives HTTP 409.
3. **Stalled work.** A corrupt compressed HTTP response kept the oldest delivery eligible after failure. It now receives retry backoff. In a two-worker race, the loser used to return idle while another order waited. It now selects the next eligible delivery.
4. **Demo and release evidence.** The terminal demo prints the durable sale, refund, and inbox status before each restart. The page-two failure fixture starts with an older checkpoint so premature advancement is observable even when the entire test finishes in one second.

All reproduced issues above have passing regression coverage. Both independent Python checks for the original CLI also passed after integration.

## Inventory, diagnostics and benchmark

Baseline: 15 original tests (221 assertions) and 20 Shopify tests (153 assertions). Final: `bin/check` passed 22 tests (300 assertions) including the seven new tests, and `bin/shopify-check` passed 20 tests (153 assertions). Zero failures, errors, or skips.

Ranked probes, all closed:

1. Incorrect stock or double application. Two runs from a directory with independent stock adjustments returned the same duplicate receipt and 25 units. The killed child emitted zero stdout bytes. A separate SQLite reader observed all three events before replay.
2. Misleading gap-closure timing. An independent call-count probe attributed 1,000 timed calls to each batch and one to gap closure. The 10,000 buffering calls happened before its timer.
3. Inconsistent diagnostics or writes. An uncommitted writer was invisible to doctor. A sparse maximum sequence used an integer primary-key range search. A WAL probe exposed a generic open failure, now reported explicitly without creating sidecars. The missing-file check created nothing. After both suites, doctor, inventory demo and full benchmark, the caller's pre-existing stalled database compared byte-for-byte equal to its backup.

To reproduce, run the reviewer walkthrough in README, followed by `"$project/bin/check"`, `"$project/bin/shopify-check"`, and `"$project/bin/benchmark"`. The measured output is in [benchmark/results.json](benchmark/results.json).
