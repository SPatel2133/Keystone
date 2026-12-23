require "json"
require "open3"
require "openssl"
require "tmpdir"

# The disposable cluster that bin/kubernetes-demo runs: creating it, putting
# Keystone on it and asking it things. Every command names this cluster's own
# access file, so whichever cluster kubectl normally talks to is never touched.
module DemoCluster
  ROOT = File.expand_path("../..", __dir__).freeze
  FILES = File.join(ROOT, "deploy/kubernetes/demo").freeze
  NAME = "keystone".freeze
  SHOPS = JSON.parse(File.read(File.join(FILES, "config.json"))).fetch("shops").keys.freeze
  # Started once PostgreSQL answers, because each opens the ledger first.
  KEYSTONE = "app in (webhook, worker, exporter, reconcile)".freeze
  OTHERS = "app notin (webhook, worker, exporter, reconcile)".freeze
  Failed = Class.new(StandardError)

  module_function

  def run(*command, input: nil)
    output, errors, status = Open3.capture3(*command, stdin_data: input.to_s, chdir: ROOT)
    raise Failed, "#{command.first(6).join(" ")} failed:\n#{(output + errors).lines.last(15).join}" unless status.success?

    output
  end

  def up
    missing = %w[docker kind kubectl].reject { |tool| system("command -v #{tool} > /dev/null") }
    raise Failed, "install #{missing.join(", ")} first" unless missing.empty?
    raise Failed, "Docker is not running" unless system("docker info > /dev/null 2>&1")

    unless exists?
      step("Creating a cluster of three machines") do
        run("kind", "create", "cluster", "--config", File.join(FILES, "kind.yaml"), "--kubeconfig", access_file, "--wait", "120s")
      end
    end
    save_access
    step("Building Keystone's image") { build }
    step("Starting PostgreSQL, the simulated Shopify, Prometheus and Grafana") do
      kubectl("apply", "-f", File.join(ROOT, "deploy/kubernetes/base/namespace.yaml"))
      make_certificates unless secret?("shopify-tls")
      apply(OTHERS)
      ready("statefulset/postgres")
    end
    step("Starting Keystone") do
      again = !kubectl("get", "deployments", "-l", KEYSTONE, "-o", "name").strip.empty?
      apply(KEYSTONE)
      # The image keeps its name when it is rebuilt, so running pods need telling.
      kubectl("rollout", "restart", "deployment", "webhook", "worker", "exporter", "shopify") if again
      %w[webhook worker exporter shopify prometheus grafana].each { |name| ready("deployment/#{name}") }
    end
  end

  def down
    run("kind", "delete", "cluster", "--name", NAME)
    File.delete(access_file) if File.exist?(access_file)
  end

  def exists? = run("kind", "get", "clusters").lines(chomp: true).include?(NAME)

  def access_file = File.join(Dir.tmpdir, "keystone-demo-#{Process.uid}.kubeconfig")

  def save_access
    raise Failed, "there is no demo cluster: run bin/kubernetes-demo up" unless exists?

    config = run("kind", "get", "kubeconfig", "--name", NAME)
    File.open(access_file, "w", 0o600) { |file| file.write(config) }
  end

  def kubectl(*arguments, input: nil)
    run("kubectl", "--kubeconfig", access_file, "--namespace", NAME, *arguments, input: input)
  end

  # A page served inside the cluster, fetched through the cluster's own API.
  def get(service, port, path) = kubectl("get", "--raw", "/api/v1/namespaces/#{NAME}/services/#{service}:#{port}/proxy/#{path}")

  def sql(query)
    kubectl("exec", "postgres-0", "-c", "postgres", "--", "psql", "-U", "ledger", "-d", "ledger", "-X", "-At", "-c", query)
  end

  # Keystone's own commands, in a pod that the test never kills.
  def keystone(*command) = kubectl("exec", "deployment/exporter", "--", *command)

  def pods(app) = JSON.parse(kubectl("get", "pods", "-l", "app=#{app}", "-o", "json")).fetch("items")

  # SIGKILL from the machine the pod runs on, which is what running out of memory
  # looks like. The program gets no chance to finish or to say goodbye.
  def kill(pod)
    container = pod.dig("status", "containerStatuses", 0, "containerID").delete_prefix("containerd://")
    run("docker", "exec", pod.dig("spec", "nodeName"), "sh", "-c",
        "kill -KILL \"$(crictl inspect --output go-template --template '{{.info.pid}}' #{container})\"")
  end

  def ready(resource, seconds: 240) = kubectl("rollout", "status", resource, "--timeout=#{seconds}s")

  def apply(selector) = kubectl("apply", "-k", FILES, "-l", selector)

  def build
    run("docker", "build", "--target", "keystone", "-t", "keystone:demo", ".")
    run("docker", "build", "--target", "demo-shopify", "-t", "keystone-shopify:demo", ".")
    run("kind", "load", "docker-image", "keystone:demo", "keystone-shopify:demo", "--name", NAME)
  end

  def secret?(name) = !kubectl("get", "secret", name, "--ignore-not-found", "-o", "name").strip.empty?

  # A throwaway certificate for the simulated shops' domains, made afresh for
  # each cluster. Only the demo's own workers are told to trust it.
  def make_certificates
    authority_key, server_key = Array.new(2) { OpenSSL::PKey::EC.generate("prime256v1") }
    authority = certificate("Keystone demo authority", authority_key, "basicConstraints" => "critical,CA:TRUE",
                                                                      "keyUsage" => "critical,keyCertSign")
    server = certificate("Keystone demo Shopify", server_key, issuer: authority, signer: authority_key,
                                                              "subjectAltName" => SHOPS.map { |shop| "DNS:#{shop}" }.join(","))
    secret = { apiVersion: "v1", kind: "Secret", metadata: { name: "shopify-tls" },
               stringData: { "ca.crt" => authority.to_pem, "tls.crt" => server.to_pem, "tls.key" => server_key.to_pem } }
    kubectl("apply", "-f", "-", input: JSON.generate(secret))
  end

  def certificate(name, key, issuer: nil, signer: key, **extensions)
    made = OpenSSL::X509::Certificate.new
    made.version = 2
    made.serial = OpenSSL::BN.rand(64)
    made.subject = OpenSSL::X509::Name.new([["CN", name]])
    made.issuer = issuer ? issuer.subject : made.subject
    made.public_key = key
    made.not_before = Time.now - 3600
    made.not_after = Time.now + (365 * 24 * 3600)
    factory = OpenSSL::X509::ExtensionFactory.new(issuer || made, made)
    extensions.each do |extension, value|
      made.add_extension(factory.create_extension(extension, value.delete_prefix("critical,"), value.start_with?("critical,")))
    end
    made.sign(signer, "SHA256")
  end

  def step(name)
    began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    print "#{name}... "
    result = yield
    puts format("done (%.0f s)", Process.clock_gettime(Process::CLOCK_MONOTONIC) - began)
    result
  end
end
