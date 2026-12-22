#!/usr/bin/env ruby
# Opens IDLE connections that never send anything, then times one signed webhook.
# Usage: ruby benchmark/shopify_idle.rb [IDLE]
require_relative "../lib/event_consumer/bundle"
require_relative "../test/support/shopify_scenarios"
require "socket"

idle = Integer(ARGV.fetch(0, "100"))
now = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }

ShopifyFixture.run do |run|
  run.with_endpoint do
    connection = run.connection
    port = connection.port
    connection.finish if connection.started?
    sockets = Array.new(idle) { TCPSocket.new("127.0.0.1", port) }
    sleep 0.5
    started = now.call
    answer = begin
      body = JSON.generate(id: 101, admin_graphql_api_id: "gid://shopify/Order/101")
      Net::HTTP.start("127.0.0.1", port, nil, read_timeout: 40, max_retries: 0) do |http|
        http.post("/webhooks", body,
                  "X-Shopify-Hmac-Sha256" => [OpenSSL::HMAC.digest("SHA256", ShopifyFixture::SECRET, body)].pack("m0"),
                  "X-Shopify-Shop-Domain" => ShopifyFixture::ALPHA, "X-Shopify-Topic" => "orders/updated",
                  "X-Shopify-Webhook-Id" => "one").code
      end
    rescue StandardError => error
      error.class.name
    end
    puts JSON.generate(idle_connections: idle, answer: answer, seconds: (now.call - started).round(2))
    sockets.each(&:close)
  end
end
