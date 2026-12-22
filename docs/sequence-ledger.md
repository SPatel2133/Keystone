# The older sequence ledger

The original sequence-based ledger behind `bin/ledger`: its crash demo, walkthroughs, storage notes and benchmark sample.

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

[Machine trace](../evidence.jsonl) · [Step-by-step walkthrough](#the-ledger-step-by-step) · [Architecture and invariants](architecture.md) · [Benchmark](benchmarks.md) · [Verification](../VERIFICATION.md)

## The ledger, step by step

There are two tables. In `events(seq PRIMARY KEY, delta)`, a row records the first durable payload for that sequence. The single `checkpoint(cursor, balance)` row answers a different question: how far can the consumer apply the stream without skipping anything? SQLite stores the balance as decimal text so a sum of signed 64-bit deltas can grow beyond 64 bits.

1. Deliver `1:+5`. Write the event and checkpoint `(1,5)` in one transaction. Deliver `3:+2`. Save the row, but leave the checkpoint at `(1,5)` because sequence 2 is missing.
2. Deliver `2:-1`. The transaction inserts 2 and sees both 2 and 3 in order. The checkpoint becomes `(3,6)`. An identical payload for 3 is now a duplicate. A new delta for 3 conflicts with the retained row.
3. Mark a line at COMMIT. Kill the worker on either side. Before the line, the transaction rolls back and the retry returns `accepted`. After the line, the sender still gets no receipt, but the retry returns `duplicate`. The rows and the checkpoint agree in both cases.
4. Move the insert into a separate commit. A kill immediately after that commit leaves all three rows durable and the checkpoint at `(1,5)`. Retrying 2 sees its stored identity and returns a duplicate with the stale checkpoint. The complete durable prefix already sums to 6. This is why checking the receipt or row count alone misses the failure.

Run `test/whiteboard` from the project root to compare the deliberately broken scratch copy with the intact executable. Run `bin/demo` for the two supported crash seams.

## How the design translates to production

**PostgreSQL.** Give each stream a checkpoint row and use a unique key on `(stream_id, seq)` for events. In one transaction at READ COMMITTED, lock the stream checkpoint with `SELECT ... FOR UPDATE` before reading or inserting its event. All writers for that stream must take that lock first. Compare any existing delta, drain the prefix, and commit the checkpoint before returning a receipt. Two workers racing on one stream then serialize, while independent streams can advance concurrently. On a deadlock or serialization failure, retry the entire transaction with a bounded deadline. [PostgreSQL row locks](https://www.postgresql.org/docs/current/explicit-locking.html) · [Transaction retries](https://www.postgresql.org/docs/current/mvcc-serialization-failure-handling.html)

**Kafka or SQS.** Commit the SQLite event and checkpoint before acknowledging delivery. For Kafka, disable automatic offset commits and commit the next offset only after all earlier offsets in the partition have durable outcomes. For SQS, delete the message after that commit. A death in between can redeliver the message. A stable application sequence and its original delta absorb the replay. If processing also sends an email or charges a card, store an outbox entry in the same transaction and use a stable idempotency key with the external service. [Kafka delivery semantics](https://kafka.apache.org/41/design/design/) · [SQS at-least-once delivery](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/standard-queues-at-least-once-delivery.html)

**SQLite durability.** The local benchmark observed DELETE journaling, FULL synchronous mode (2), and 4,096-byte pages. The kill harness terminates a real child while the OS and filesystem stay running. A separate connection checks committed rows before the retry. A host power loss also tests whether the filesystem and device honor flushes. WAL would place committed changes in a separate log until checkpointed into the main file; an open reader can delay checkpoint progress. Include those sidecars in storage accounting and use SQLite-aware backups. The measured journal and synchronous settings are in the [benchmark artifact](../benchmark/results.json). [SQLite synchronization levels](https://sqlite.org/pragma.html#pragma_synchronous) · [Write-ahead logging](https://sqlite.org/wal.html)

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

## Single-writer benchmark

Run `bin/benchmark --full` for the 100,000-event workload, or `bin/benchmark --smoke` to check the same paths quickly. This single-writer sample used an Apple M5 with 16 GiB, Ruby 3.4.13 and SQLite 3.54.1. On Linux (Ubuntu x86_64), `bin/benchmark --full` ran ordered inserts at 917 ack/s (p50 0.96 ms, p95 1.59 ms) and identical retries at 6,516/s ([results](../VERIFICATION.md#final-integrated-run)).

| Measured boundary | Samples | Throughput | p50 / p95 |
| --- | ---: | ---: | ---: |
| Ordered inserts, in-process | 100,000 | 3,716/s | 0.251 / 0.346 ms |
| Identical retries, in-process | 100,000 | 15,978/s | 0.059 / 0.067 ms |
| Ordered inserts, fresh CLI process per event | 20 | 14.35/s | 69.363 / 71.533 ms |

Each in-process call opens SQLite, takes a write reservation, commits one request and closes the database. CLI timing also includes spawning Ruby, loading Bundler, parsing and emitting JSON, and waiting for exit. With 10,000 events already buffered, one in-process gap-closing delivery took **22.549 ms**. Setup and state verification run outside the timer.

The initialized database grew from 12,288 to 901,120 bytes, or **888,832 bytes for 100,000 unique events** (8.89 bytes/event with these integer keys and +1 payloads). Replaying all 100,000 left the row count at 100,000. Rollback journal mode was DELETE, synchronous was FULL (2), and pages were 4,096 bytes. All measured sidecars were absent after close. No WAL checkpoint ran. [Full machine-readable sample](../benchmark/results.json)

## Optional storage maintenance

Run `bin/maintain /path/to/ledger.sqlite3` during a quiet period. It validates the existing schema under an exclusive lock and runs SQLite VACUUM. A missing path or busy writer yields a diagnostic and a nonzero exit. Ordinary delivery never runs maintenance.

With 257 free pages, the test database shrank from 1,064,960 to 12,288 bytes. A fully live 12,288-byte fixture stayed the same size. All event identities survive, including pending rows. Deleting applied rows would let a conflicting historical retry be accepted with a different delta. Inspect the scratch reproduction with `bin/check -n /MaintenanceTest/`. [Maintenance tests](../test/maintenance_test.rb)

## Setup and original demo

Tested on macOS arm64 and Linux (Ubuntu) x86_64 with Ruby 3.4.13, Bundler 4.1.0, sqlite3 gem 2.10.2 and SQLite 3.54.1. CI also runs the PostgreSQL tests against PostgreSQL 16.

Linux CI is configured for Ubuntu 22.04. To try the sequence CLI as an installed RubyGem, see the [local gem installation](../VERIFICATION.md#reproduce-the-isolated-gem-install).

Run these commands from the project directory. `bin/setup` checks the Ruby
version in `.ruby-version`, installs the locked gems, and runs
`bin/shopify-ops-demo` against a scratch directory. It is safe to rerun.

```sh
bin/setup
bin/check
bin/demo
bin/demo --evidence > evidence.jsonl
```

The demo creates and removes its own scratch databases. It shows the sequence order 1, 3, 2, two real process kills, the SQLite rows before each retry, and a rejected conflict. The checked-in [evidence](../evidence.jsonl) records expected and observed results, versions, and a digest of the source, test, and dependency files. See [verification](../VERIFICATION.md) for the release commands and results.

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
