# PostgreSQL backend

SQLite keeps the whole ledger in one file on one machine. PostgreSQL runs the same
rules for workers on several machines.

## Setting it up

Install the optional driver with
`bundle config set --local with postgres && bundle install`, then set
`SHOPIFY_LEDGER_POSTGRES_URL`. Commands create or upgrade the tables themselves and
record the version in `schema_migrations`. When nothing needs upgrading they only
read it, so they never lock a busy table. An upgrade that cannot get its lock within
2 s gives up and can be run again. Building a new index blocks writes on a large
table, so restart all processes together, at a quiet time.

`SHOPIFY_LEDGER_INBOX=postgres bin/shopify-webhook` stores webhooks there. The URL
alone never moves them, so the switch is always deliberate.

```sh
bin/shopify-pg-worker --drain            # add --limit N to cap outcomes
bin/shopify-pg-worker --watch
bin/shopify-pg-worker reconcile --all    # or one SHOP
bin/shopify-pg-worker status --prometheus
bin/shopify-pg-worker summary SHOP
bin/shopify-pg-worker audit SHOP --order ORDER_GID
bin/shopify-pg-worker deliveries list SHOP --state parked
bin/shopify-pg-worker deliveries retry SHOP WEBHOOK_ID
```

## How it differs from SQLite

- **Claims are leases.** A worker claims a delivery with
  `UPDATE … WHERE id = (SELECT … FOR UPDATE SKIP LOCKED LIMIT 1) RETURNING …`. A
  process ID means nothing on another machine, so the claim lasts as long as the
  longest possible fetch (76 s with the default settings), measured on the
  database's clock. A worker that is killed holds its claim until then. One that is
  stopped hands it back.
- **Each order is recorded in its own transaction,** which first locks that order's
  deliveries in ID order. A batch holding several orders' payments could deadlock
  with another worker.
- **Shop turns and slot limits are per process.** Several workers together can run
  more fetches for one shop than `worker_shop_concurrency`.
- **Two workers can fetch the same order at once.** That wastes a request but cannot
  count a payment twice.

## When the database misbehaves

- **Webhooks** that arrive together share one commit. A locked or stalled database
  answers 503 within about 2 s instead of hanging, and Shopify sends the webhook
  again. Every commit asks for `synchronous_commit = on`, whatever the server's
  default.
- **Workers** retry after a deadlock or a lost connection without using up an
  attempt. Data PostgreSQL refuses does use one, so a bad delivery is eventually
  parked and never blocks the rest. A drain stops after five database failures in a
  row.
- **A restart** needs nothing from you. Webhook servers answer 503 while the database is
  down, and they, `--watch` workers and the exporter connect again once it is back. A
  webhook that arrives to a dead connection is saved over a new one, not refused.
- **Not covered:** a network that goes silent without closing the connection is only
  noticed by TCP keepalives, and a commit waiting for a synchronous standby that is
  down cannot be timed out.

Backup, restore, maintenance and shop moves are SQLite-only. On PostgreSQL those jobs
belong to its own tools: `pg_dump` takes one consistent snapshot while workers keep
writing, and autovacuum replaces `bin/shopify-maintain`.

## Tests

`bin/shopify-check` also runs the PostgreSQL tests when
`SHOPIFY_LEDGER_POSTGRES_URL` points at a disposable database. CI does this against
PostgreSQL 16. Most of the SQLite tests run a second time against PostgreSQL, and
`bin/shopify-fuzz --postgres` runs the same random operations there.
