# PostgreSQL backend

How the PostgreSQL backend runs the same payment rules as SQLite for workers on several machines.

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
