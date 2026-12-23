# Keystone

Keystone keeps a Shopify shop's payment totals right when things crash. It
records every sale and refund once, even if Shopify sends the same notice twice
or the program is killed halfway. It is written in Ruby and runs on SQLite or
PostgreSQL.

**[Crash it yourself in the live demo](https://spatel2133.github.io/Keystone/demo/)**, which replays recordings of real runs.

[![Verify Keystone](https://github.com/SPatel2133/Keystone/actions/workflows/verify.yml/badge.svg?branch=main)](https://github.com/SPatel2133/Keystone/actions/workflows/verify.yml?query=branch%3Amain)

![A terminal run: a failed order is retried and a missed order is recovered](docs/demo.gif)

## What was tested

- **A real shop.** Totals for 11 orders in a Shopify development store matched
  Shopify's exactly.
- **Sudden kills.** The webhook server was killed 30 times under load, after
  confirming 21,257 webhooks. None was lost or stored twice.
- **Power cuts.** The database log was cut at 2,628 points. Every webhook
  confirmed before the cut was still there. No real plug was pulled.
- **A Kubernetes cluster.** Servers, workers, the database and a whole machine were killed
  while orders arrived. All 48,238 confirmed webhooks were saved, and both shops' totals
  matched to the cent.
- **Random trouble.** A fuzzer mixes crashes, API faults, duplicates and missed
  webhooks, and checks every step against a model.

## Speed

Measured on an Apple M5 with Shopify's API simulated. [Full conditions and ranges](docs/benchmarks.md).

| | |
| --- | --- |
| Webhooks saved per second, 32 senders, no workers running | about 2,550 |
| The same, with two workers running | about 1,620 |
| Orders per second, one worker, 16 parallel fetches, 50 ms API | about 210 |
| Checking 200 orders against Shopify, 50 ms API | 1.4 s |
| A healthy shop's wait while another shop's API is down | 0.44 s |

## Try it

You need Ruby 3.4.13, and no Shopify account.

```sh
git clone https://github.com/SPatel2133/Keystone
cd Keystone
bin/setup
bin/shopify-demo
```

The demo records a $100 sale, then kills a worker before and after it saves a
$25 refund. Both times the total ends at $75. To run it for a real shop, see
[Running Keystone](docs/running.md).

## On Kubernetes

One command puts Keystone on a disposable cluster on your own computer, with a Grafana
dashboard. Another sends it orders while it kills servers, workers and the database, then
checks every total. GitHub runs the same test on every push. [How to run it](docs/kubernetes.md).

![The dashboard during the test. Each dotted line is a kill, and every graph recovers](docs/grafana.png)

## How it works

```mermaid
flowchart LR
  S[Shopify] -->|signed webhook| W[Webhook server]
  W -->|"save, then answer 200"| I[(Inbox)]
  I -->|"claim, shops in turn"| K[Workers]
  K -->|"what happened on this order?"| A[Shopify API]
  K -->|"payments and 'done', in one transaction"| L[(Ledger)]
  R[Reconciliation] -->|"which orders changed?"| A
  R -->|"add anything missed"| L
```

A webhook only says that an order changed. The worker asks Shopify what is true
now and records any payment it has not seen, identified by Shopify's own
transaction ID. So duplicates, reordering and retries cannot change the total.

| If this happens | What survives | What happens next |
| --- | --- | --- |
| Killed before answering Shopify | The webhook | Shopify sends it again and the copy is ignored |
| Killed while fetching | The webhook and its claim | Another worker takes over |
| Killed before saving a payment | The webhook | The order is fetched again |
| Killed just after saving | The payment and "done" together | Nothing is left to do |
| A webhook never arrives | Everything else | Reconciliation finds the payment |
| One order can never be read | Every other order | It is set aside, and `bin/shopify-status` says so |

## Read the code

- [`inbox.rb`](lib/shopify_ledger/inbox.rb): saves webhooks in groups before answering.
- [`worker.rb`](lib/shopify_ledger/worker.rb): claims, fetches and records orders.
- [`payments.rb`](lib/shopify_ledger/payments.rb): decides what counts as money.
- [`power_loss.rb`](test/support/power_loss.rb): cuts the log and checks what comes back.

## Limits

- Speed was measured on one Mac against a simulated Shopify, not in production.
- SQLite allows one writer at a time. For workers on several machines, use PostgreSQL.
- Chargebacks and disputes are not recorded. Shopify reports them separately.
- It handles the `orders/updated` and `refunds/create` webhooks. A public App
  Store app would also need Shopify's privacy webhooks.

## More

| | |
| --- | --- |
| [Running Keystone](docs/running.md) | Configuration, the server and the workers |
| [Operating the ledger](docs/operations.md) | Health, metrics, backup, restore and moving shops |
| [What counts as money](docs/payments.md) | Payment kinds, statuses and currencies |
| [PostgreSQL](docs/postgres.md) | Workers on several machines |
| [Kubernetes](docs/kubernetes.md) | Running every part in a cluster, and what happens when parts die |
| [Architecture](docs/architecture.md) and [design decisions](docs/decisions.md) | How it fits together, and why |
| [How it is tested](docs/testing.md) and [measured](docs/benchmarks.md) | The fuzzer, the real store and the benchmarks |
| [Verification log](VERIFICATION.md) | Every recorded run, including what failed |
| [The older sequence ledger](docs/sequence-ledger.md) | The small consumer this project grew from |

[MIT licence](LICENSE)
