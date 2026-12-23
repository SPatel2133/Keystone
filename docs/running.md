# Running Keystone

How to configure and run the Shopify ledger's webhook service and workers, including retries, concurrency and claims.

## Configuration

Set `SHOPIFY_LEDGER_CONFIG` to the path of a local JSON configuration. The
database path is resolved relative to that file. Keep the file outside version
control and use a different database from the [older sequence ledger](sequence-ledger.md).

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

Everything else is optional:

| Setting | Default | What it does |
| --- | --- | --- |
| `worker_concurrency` | 1 | Orders one worker or reconciliation fetches at the same time, up to 64 |
| `worker_shop_concurrency` | half of that | How many of those one shop can hold |
| `max_attempts` | 12 | Failed attempts before a delivery is parked |
| `api_attempts` | 3 | Tries per Shopify request, up to 10 |
| `api_read_timeout` | 10 s | How long a Shopify request waits for data |
| `request_timeout` | 5 s | Time a sender has to deliver a whole webhook |
| `max_body_bytes` | 5 MiB | Largest webhook accepted. Bigger ones get 413, and reconciliation picks the order up |
| `max_connections` | 100 | Connections served at the same time |
| `shutdown_timeout` | 10 s | Hard limit for stopping |
| `databases` | none | [Extra files to route shops to](operations.md#routing-shops-to-databases-and-moving-a-shop) |

## The webhook server

```sh
export SHOPIFY_LEDGER_CONFIG=/path/to/shopify-ledger.local.json
bin/shopify-webhook
```

The service listens on IPv4 localhost at port 9292 by default. Set
`SHOPIFY_LEDGER_PORT` to change the port. Set `SHOPIFY_LEDGER_BIND` to another IP
address, such as `0.0.0.0`, only when something else keeps outsiders away from
`/healthz` and `/metrics`, as in [Kubernetes](kubernetes.md). SIGTERM answers every
webhook already received, then stops.

It needs an HTTPS proxy in front. The proxy should:
- forward only `POST /webhooks`. `/healthz` and `/metrics` are for you, not the internet;
- buffer whole requests before passing them on, so slow senders wait there;
- keep idle connections to this server for less than `request_timeout`;
- never log bodies or signatures. Shopify signs only the body, so a captured
  request could be replayed with another shop's name. That cannot change a total,
  but it can create work.

### Changing the client secret

Shopify can keep signing with the old secret for a while after you rotate it. List
the new one first, then the old one, and restart:

```json
"secret": ["NEW_CLIENT_SECRET", "OLD_CLIENT_SECRET"]
```

Remove the old one when `shopify_webhook_old_secret_total` in `/metrics` stops rising.

### Connecting Shopify

Register `orders/updated` and `refunds/create` on the HTTPS endpoint. For order reads, use a configured shop token with `read_orders` and
Shopify's applicable data permissions. Trusted configuration selects the
destination and token. The HTTP loopback override is used by the synthetic
fixtures.

## Workers and reports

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
