# Keystone on Kubernetes

Keystone runs as several copies on several machines, all sharing one PostgreSQL
database. This page covers the files in [`deploy/kubernetes`](../deploy/kubernetes)
and a demo that runs all of it on one computer and then breaks it on purpose.

![The Grafana dashboard while the test kills servers, workers and PostgreSQL](grafana.png)

*Two and a half minutes of the test. Each dotted line is a kill. The gap is PostgreSQL's:
webhooks are refused for a moment, then sent again and saved.*

## Try it

You need Docker, [kind](https://kind.sigs.k8s.io), kubectl and Ruby 3.4.13. On a Mac,
`brew install colima docker kind kubernetes-cli`, then
`colima start --cpu 4 --memory 6 --mount none`.

```sh
bin/kubernetes-demo up          # a cluster of three machines, each a container
bin/kubernetes-demo dashboard   # Grafana at http://localhost:3000, until Ctrl-C
bin/kubernetes-demo test        # in another terminal, about three minutes
bin/kubernetes-demo down        # deletes the cluster and everything in it
```

The first `up` downloads about 1.5 GB. The commands only ever talk to the cluster they
made, whatever cluster kubectl normally uses.

## What the test does

A [simulated Shopify](../test/kubernetes/shopify_simulator.rb) takes 40 orders a second for two
shops and sends a signed webhook for each change. It loses 2% of them, repeats 3%, fails
2% of the API requests made to it, and sends a webhook again when it is not answered
with 200. Meanwhile [the test](../test/kubernetes/survival.rb):

1. replaces all three webhook servers with a rolling update;
2. kills webhook servers, workers and PostgreSQL with SIGKILL, eight times in a minute,
   and with `--lose-machine` also switches off a whole machine;
3. lets reconciliation look for the webhooks that Shopify lost;
4. compares the ledger with what Shopify knows, to the cent.

Two runs of the finished version, on a MacBook Air (Apple M5) with 4 processors and 6 GB
for the whole cluster. `--lose-machine` also switches off one of the two machines that run
Keystone, for two minutes:

|  | `test` | `test --lose-machine` |
| --- | --- | --- |
| Orders | 3,600 | 8,400 |
| Containers killed | 8 | 8, and a machine |
| Webhooks confirmed to Shopify, then missing | 0 of 4,209 | 0 of 10,038 |
| Webhooks that failed during the rolling update | 0 of 1,429 | 0 of 1,428 |
| Longest time without saving a webhook, when PostgreSQL was killed | 1.7 s | 1.7 s |
| The same, while a machine was off |  | 1.4 s |
| Slowest order to be processed | 52 s | 52 s |
| Both shops' totals | the same as Shopify's | the same as Shopify's |

Five earlier runs passed too. In all seven, none of 48,238 confirmed webhooks was missing
and 48,639 payments matched. The [verification log](../VERIFICATION.md#on-kubernetes)
has each run, including the ones that failed.

The slowest orders are ones that a killed worker had claimed. They wait until its claim runs
out. When a machine goes, Kubernetes takes 73 to 90 s to give up on it and start its
servers and workers on the other one. Until then, webhooks sent to its servers get no answer
and are sent again: 927 times in 6,852 tries here.

## What it found

- **Servers that never recovered.** The first run failed. A webhook server that tried to
  reconnect while PostgreSQL was still restarting refused every webhook from then on, until
  something restarted it. The driver closes a connection for good when a reconnection fails,
  and each later try reused the closed one. Workers and the exporter had the same fault. The
  earlier tests had missed it because they only cut connections while the server stayed up.
  [`postgres_outage_test.rb`](../test/shopify/postgres_outage_test.rb) now takes the database
  away and brings it back, for all three programs.
- **One refused webhook for each server.** After PostgreSQL was replaced, each webhook server
  refused the next webhook, because a dead connection only shows itself when it is used. The
  webhook is now saved over a new connection instead.
- **Two workers on one machine.** When that machine was switched off, orders waited until
  Kubernetes had started workers on the other one. Copies are now spread evenly after a rolling
  update too.

## What runs

```mermaid
flowchart LR
  S([Shopify]) -->|webhooks| W[webhook ×3]
  W -->|"save, then answer 200"| P[(PostgreSQL)]
  P --> K[worker ×2]
  K <-->|"fetch the order"| S
  K -->|"record its payments"| P
  C[reconcile, every 15 min] <-->|"which orders changed?"| S
  C --> P
  E[exporter] --> P
  G[Prometheus and Grafana] --> W & E
```

`base` holds Keystone's own parts. `demo` adds the rest: PostgreSQL, the simulated
Shopify, Prometheus and Grafana.

## Choices

- **Readiness does not ask the database.** `/healthz` does, so using it would take every
  webhook server out of service at once when PostgreSQL restarts, and for up to a minute
  after it is back. A server that cannot save answers 503, and Shopify sends the webhook
  again. `/healthz` and the [alerts](../deploy/kubernetes/demo/alerts.yaml) are for people.
- **A webhook server waits five seconds before it stops.** Kubernetes stops sending it new
  connections at the same moment as it asks it to stop, and the news takes a moment to
  arrive everywhere.
- **Workers get 90 seconds to finish,** longer than the slowest possible fetch. One that is
  killed holds its orders until its claim runs out, 76 seconds with the default settings.
  Another worker then takes them.
- **Workers have no health check.** A stuck one shows up as webhooks that keep waiting,
  which has an alert, and its claims run out either way.
- **Nothing runs as root or can write to its own disk,** and only Prometheus can ask
  Kubernetes anything.

## Using it for real

`kubectl apply -k deploy/kubernetes/base` needs:

- an image: build it with `docker build --target keystone`, push it to your registry, and
  name it in your own overlay under `images`;
- a Secret named `keystone` in the `keystone` namespace, with `config.json`
  ([its settings](running.md#configuration)) and `postgres-url`. `"database"` must be in
  the file, but is not used with PostgreSQL;
- PostgreSQL with backups. The demo's single copy is not one to rely on;
- something in front that handles HTTPS and forwards only `POST /webhooks`, as
  [described here](running.md#the-webhook-server).

## Not covered

The machines are containers on one computer, so the network between them never fails on
its own, and nothing here ran on a cloud provider. PostgreSQL is one copy: while it is
down, webhooks wait at Shopify.
