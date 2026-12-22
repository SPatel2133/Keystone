# Benchmarks

Benchmark commands for the Shopify drain, ingest, isolation, kill and operations paths, with links to their recorded results.

`ruby benchmark/shopify_drain.rb` drains 200 deliveries against a fake Admin API that answers in 50 ms. One worker processed 17.9 deliveries/s and eight processed 122.8/s, with exactly one fetch per delivery ([results](../VERIFICATION.md#concurrent-workers)).

`ruby benchmark/shopify_ingest.rb` measures webhook acknowledgments under concurrent senders and drain workers ([results](../VERIFICATION.md#webhook-ingest-under-contention)).

Webhooks that arrive together share one fully flushed commit, and write-ahead logging makes that commit cheaper. With 32 concurrent senders and no drain workers, the two raised intake from about 72 to 2,500 acknowledgments per second on an Apple M5 at the same durability setting ([results and limits](../VERIFICATION.md#five-changes-measured)). `ruby benchmark/shopify_isolation.rb` measures how long a healthy shop waits during another shop's outage. `ruby benchmark/shopify_kill.rb` kills the server under that load and checks that no acknowledged delivery is lost.

`ruby benchmark/shopify_operations.rb` times claiming a delivery and `bin/shopify-status` against 50,000 parked and 50,000 processed deliveries, and claiming with up to 5,000 shops waiting ([results](../VERIFICATION.md#measured-boundary-parked-history)).
