#!/usr/bin/env ruby
# Times REQUESTS order fetches, one after another, over TLS to a local server
# behind a proxy that holds every chunk for half of RTT_MS in each direction.
# The distance is SIMULATED: the proxy also charges one round trip when a
# connection opens, standing in for the TCP handshake it cannot delay.
# Usage: ruby benchmark/shopify_connections.rb [REQUESTS] [RTT_MS]
require_relative "../lib/event_consumer/bundle"
require "json"
require "openssl"
require "socket"

SHOP = "bench.myshopify.com".freeze
ORDER = "gid://shopify/Order/1".freeze

if ARGV.first == "--client"
  require_relative "../lib/shopify_ledger/admin"
  # Stands in for Config, which only allows the shop's own host over TLS.
  settings = Struct.new(:endpoint, :api_attempts, :api_read_timeout) do
    def api(_shop) = { "endpoint" => endpoint, "token" => "t" }
  end
  admin = ShopifyLedger::Admin.new(settings.new("https://127.0.0.1:#{ARGV[1]}/graphql.json", 1, 10), SHOP)
  requests = Integer(ARGV[2])
  admin.order_transactions(ORDER) # Loads the certificate store, once per process.
  cpu = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  requests.times { admin.order_transactions(ORDER) }
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  puts JSON.generate(ms_per_request: (elapsed * 1000 / requests).round(2),
                     client_cpu_ms_per_request: ((Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - cpu) * 1000 / requests).round(2))
  exit
end

require "open3"
require "rbconfig"
require "tempfile"
require "webrick"
require "webrick/https"

requests = Integer(ARGV.fetch(0, "100"))
rtt = Integer(ARGV.fetch(1, "30")) / 1000.0

key = OpenSSL::PKey::RSA.new(2048)
certificate = OpenSSL::X509::Certificate.new
certificate.version = 2
certificate.serial = 1
certificate.subject = certificate.issuer = OpenSSL::X509::Name.parse("/CN=127.0.0.1")
certificate.public_key = key.public_key
certificate.not_before = Time.now - 60
certificate.not_after = Time.now + 3600
extensions = OpenSSL::X509::ExtensionFactory.new(certificate, certificate)
certificate.add_extension(extensions.create_extension("subjectAltName", "IP:127.0.0.1"))
certificate.add_extension(extensions.create_extension("basicConstraints", "CA:TRUE", true))
certificate.sign(key, OpenSSL::Digest.new("SHA256"))

server = WEBrick::HTTPServer.new(Port: 0, BindAddress: "127.0.0.1", SSLEnable: true, SSLCertificate: certificate,
                                 SSLPrivateKey: key, AccessLog: [], Logger: WEBrick::Log.new(File::NULL))
server.mount_proc("/graphql.json") do |_request, response|
  response.body = JSON.generate(data: { order: { id: ORDER, transactions: [],
                                                 transactionsCount: { count: 0, precision: "EXACT" } } })
end
Thread.new { server.start }

# Passes bytes on after `delay`, keeping their order. `first` is added once.
def forward(from, to, delay, first)
  chunks = Queue.new
  Thread.new do
    loop do
      data = from.readpartial(65_536)
      chunks << [Process.clock_gettime(Process::CLOCK_MONOTONIC) + delay + first, data]
      first = 0
    end
  rescue IOError, SystemCallError
    chunks << nil
  end
  Thread.new do
    while (due, data = chunks.pop)
      wait = due - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      sleep wait if wait.positive?
      to.write(data)
    end
    to.close_write
  rescue IOError, SystemCallError
    nil
  end
end

proxy = TCPServer.new("127.0.0.1", 0)
connections = 0
Thread.new do
  loop do
    client = proxy.accept
    connections += 1
    upstream = TCPSocket.new("127.0.0.1", server.listeners.first.addr[1])
    forward(client, upstream, rtt / 2, rtt)
    forward(upstream, client, rtt / 2, 0)
  end
end

Tempfile.create(["bench-ca", ".pem"]) do |file|
  file.write(certificate.to_pem)
  file.close
  output, status = Open3.capture2({ "SSL_CERT_FILE" => file.path }, RbConfig.ruby, __FILE__, "--client",
                                  proxy.addr[1].to_s, requests.to_s)
  abort "client failed" unless status.success?

  puts JSON.pretty_generate({ requests: requests, simulated_rtt_ms: (rtt * 1000).round,
                              connections: connections }.merge(JSON.parse(output, symbolize_names: true)))
end
server.shutdown
