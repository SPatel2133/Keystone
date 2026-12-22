# Benchmarks

Everything here was measured on one Apple M5 (16 GiB) with Ruby 3.4.13, SQLite 3.54.1
and PostgreSQL 16.16, against a simulated Shopify on the same machine. Nothing comes
from production. Every commit was fully flushed to the drive (`fullfsync` on macOS).

"First release" is the version before webhooks shared commits, with `fullfsync` turned
on so that both sides promise the same durability. "Previous" is `aba61aa`, the version
before parallel reconciliation and the writer queue. Ranges are the lowest and highest
of the runs. The [verification log](../VERIFICATION.md#scale-and-recovery-measured) has
the conditions and what these numbers do not show.

| SQLite | First release | Previous | Now |
| --- | --- | --- | --- |
| Webhooks saved per second, 32 senders, no workers running | 72–74 | 2,501–2,583 | 2,522–2,590 |
| The same, with two workers clearing a backlog | not measured | 400–453 | 1,609–1,635 |
| …and the slowest 5% of answers took at least | not measured | 219–273 ms | 26–28 ms |
| Orders per second from one worker, 16 parallel fetches, 50 ms API | 12.1 | 187–200 | 207–211 |
| Checking 200 orders against Shopify, 50 ms API | not measured | 14.6–14.8 s | 1.34–1.36 s |
| A healthy shop's wait while another shop's API is down | 107.6 s | 0.45–0.46 s | 0.43–0.44 s |
| A webhook sent while 100 idle connections are open | not measured | 29.7 s | 4.5 s |
| One order request to Shopify over a simulated 30 ms round trip | not measured | 111 ms | 38 ms |

| PostgreSQL | Previous | Now |
| --- | --- | --- |
| Orders per second from one worker, 16 parallel fetches, 50 ms API | 16.5–16.8 | 219–224 |
| A healthy shop's wait while another shop's API is down | 104 s | 0.42–0.43 s |

## Running them

```sh
ruby benchmark/shopify_ingest.rb 1000 32 0            # webhooks, no workers
ruby benchmark/shopify_ingest.rb 4000 32 2 12000 16   # with two busy workers
ruby benchmark/shopify_drain.rb 200 50 1 sqlite 16 1  # one worker, 16 fetches
ruby benchmark/shopify_isolation.rb 20 40 16          # one shop down, one healthy
ruby benchmark/shopify_reconcile.rb 200 50 1,8,16     # reconciliation
ruby benchmark/shopify_idle.rb 100                    # 100 idle connections
ruby benchmark/shopify_connections.rb 100 30          # requests to Shopify, 30 ms away
ruby benchmark/shopify_kill.rb 30 32 7                # kills under load
ruby benchmark/shopify_operations.rb                  # claiming with a long history
SHOPIFY_POWER_LOSS_ORDERS=60 ruby -r./lib/event_consumer/bundle \
  test/shopify/power_loss_test.rb -n /every_cut/      # simulated power cuts
```

Add `postgres` as the last argument of the ingest and isolation commands, or in place of
`sqlite` for the drain, with `SHOPIFY_LEDGER_POSTGRES_URL` set. Each webhook uses a new
connection, so wait half a minute between busy runs or macOS runs out of ports.
