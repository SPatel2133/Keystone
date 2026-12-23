require "json"
require "minitest/autorun"
require "yaml"
require_relative "../../lib/event_consumer/bundle"
require_relative "../../lib/shopify_ledger/metrics"
require_relative "../../lib/shopify_ledger/parallel_worker"
require_relative "../../lib/shopify_ledger/status"

# What can be checked in deploy/kubernetes without a cluster. Running it on one
# is bin/kubernetes-demo's job.
class KubernetesFilesTest < Minitest::Test
  FILES = File.expand_path("../../deploy/kubernetes", __dir__)
  DEMO = File.join(FILES, "demo")
  MANIFESTS = Dir[File.join(FILES, "{base,demo}/*.yaml")].flat_map { |path| YAML.load_stream(File.read(path)) }
  PODS = MANIFESTS.filter_map do |manifest|
    case manifest["kind"]
    when "Deployment", "StatefulSet" then [manifest.dig("metadata", "name"), manifest.dig("spec", "template", "spec")]
    when "CronJob" then [manifest.dig("metadata", "name"), manifest.dig("spec", "jobTemplate", "spec", "template", "spec")]
    end
  end.to_h

  def container(name) = PODS.fetch(name).fetch("containers").first
  def demo_config = ShopifyLedger::Config.read(File.join(DEMO, "config.json"))

  def test_the_dashboard_and_alerts_only_use_numbers_that_keystone_reports
    page = ShopifyLedger::Metrics.new.render + ShopifyLedger::Status.prometheus([])
    types = page.scan(/^# TYPE (\S+) (\S+)$/).to_h
    reported = types.flat_map { |name, type| type == "histogram" ? %w[bucket sum count].map { |part| "#{name}_#{part}" } : [name] }
    panels = JSON.parse(File.read(File.join(DEMO, "dashboards/keystone.json"))).fetch("panels")
    alerts = YAML.load_file(File.join(DEMO, "alerts.yaml")).fetch("groups").flat_map { |group| group.fetch("rules") }
    queries = panels.flat_map { |panel| panel.fetch("targets").map { |target| target.fetch("expr") } } + alerts.map { |rule| rule.fetch("expr") }
    used = queries.flat_map { |query| query.scan(/\bshopify_[a-z_]+/) }.uniq
    refute_empty used
    assert_empty used - reported
    assert(alerts.all? { |rule| rule.dig("annotations", "summary") })
  end

  def test_no_container_runs_with_powers_it_does_not_need
    assert_equal %w[exporter grafana postgres prometheus reconcile shopify webhook worker], PODS.keys.sort
    PODS.each do |name, pod|
      assert_equal [true, "RuntimeDefault"], [pod.dig("securityContext", "runAsNonRoot"), pod.dig("securityContext", "seccompProfile", "type")], name
      pod.fetch("containers").each do |container|
        limits = container.fetch("securityContext")
        assert_equal [false, true, ["ALL"]], [limits["allowPrivilegeEscalation"], limits["readOnlyRootFilesystem"], limits.dig("capabilities", "drop")], name
        assert container.dig("resources", "limits", "memory"), name
      end
    end
    assert_equal ["prometheus"], PODS.reject { |_, pod| pod["automountServiceAccountToken"] == false }.keys
  end

  def test_other_projects_images_cannot_change_underneath_the_demo
    images = PODS.values.flat_map { |pod| pod.fetch("containers").map { |container| container.fetch("image") } }.uniq
    ours, theirs = images.partition { |image| image.start_with?("keystone") }
    assert_equal %w[keystone keystone-shopify], ours.sort
    recipe = File.read(File.expand_path("../../Dockerfile", __dir__)).scan(/^FROM (\S+:\S+)/).flatten
    nodes = YAML.load_file(File.join(DEMO, "kind.yaml"), aliases: true).fetch("nodes").map { |node| node.fetch("image") }
    (theirs + recipe + nodes).each { |image| assert_match(/:[\w.-]+@sha256:\h{64}\z/, image) }
  end

  # Kubernetes kills a pod that outlives its grace period, so each period has to
  # be longer than the program's own.
  def test_a_deploy_gives_each_program_time_to_finish
    with_defaults = ShopifyLedger::Config.new({ "database" => "x", "secret" => "x", "shops" => { "x.myshopify.com" => { "token" => "x" } } }, "/")
    assert_operator PODS.fetch("worker").fetch("terminationGracePeriodSeconds"), :>, ShopifyLedger::ParallelWorker.lease(with_defaults)
    pause = container("webhook").dig("lifecycle", "preStop", "sleep", "seconds")
    assert_operator PODS.fetch("webhook").fetch("terminationGracePeriodSeconds"), :>, pause + with_defaults.shutdown_timeout
  end

  # Sent anywhere else, the workers' requests would leave the cluster.
  def test_the_demo_shops_names_lead_to_the_simulator
    service = MANIFESTS.find { |manifest| manifest["kind"] == "Service" && manifest.dig("metadata", "name") == "shopify" }
    patches = YAML.load_file(File.join(DEMO, "kustomization.yaml")).fetch("patches").map { |patch| YAML.safe_load(patch.fetch("patch")) }
    aliases = patches.flat_map { |patch| (patch["kind"] == "CronJob" ? patch.dig("spec", "jobTemplate") : patch).dig("spec", "template", "spec", "hostAliases") }
    assert_equal 2, aliases.size
    aliases.each { |entry| assert_equal [service.dig("spec", "clusterIP"), demo_config.shops], entry.values_at("ip", "hostnames") }
  end
end
