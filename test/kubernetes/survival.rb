require "uri"
require_relative "cluster"

# While the simulated Shopify sends orders, replaces every webhook server with a
# rolling update and then kills webhook servers, workers and PostgreSQL. Then it
# lets reconciliation look for the webhooks that Shopify lost, and compares the
# ledger with what Shopify knows, to the cent.
class SurvivalTest
  # Spread evenly over the time given. PostgreSQL is killed once, because
  # Kubernetes would restart it a second time only after a wait.
  KILLS = %w[webhook worker webhook postgres worker webhook worker webhook].freeze
  UPDATE_SECONDS = 30
  # Long enough for a killed worker's claims to run out and its orders to be
  # fetched again.
  PATIENCE = 180
  # The machine that runs Keystone and nothing else. Kubernetes gives up on it
  # after about 50 s, and moves its work half a minute later.
  MACHINE = "keystone-worker2".freeze
  MACHINE_SECONDS = 120

  def initialize(seconds: 60, rate: 40, seed: 1, lose_machine: false)
    @seconds = seconds
    @rate = rate
    @random = Random.new(seed)
    @seed = seed
    @lose_machine = lose_machine
    @checks = []
    @killed = Hash.new(0)
  end

  def run
    DemoCluster.save_access
    start_empty
    puts "Replacing all three webhook servers while #{@rate} orders a second arrive"
    update = traffic(UPDATE_SECONDS, lose: 0) { replace_servers }
    puts "Killing containers for #{@seconds} s while #{@rate} orders a second arrive"
    kills = traffic(@seconds, lose: 0.02) { kill_containers }
    phases = { "rolling_update" => update, "kills" => kills }
    phases["machine_lost"] = lose_machine if @lose_machine
    caught_up = drain
    repaired = reconcile
    compare(phases, repaired)
    report(phases, caught_up, repaired)
  end

  private

  # A new simulator has no orders yet, and the ledger is emptied to match. The
  # containers are new too: Kubernetes makes one that keeps dying wait longer
  # before each restart, so an earlier test would slow this one down.
  def start_empty
    DemoCluster.kubectl("delete", "pod", "postgres-0")
    DemoCluster.ready("statefulset/postgres")
    DemoCluster.kubectl("rollout", "restart", "deployment/shopify", "deployment/worker")
    %w[shopify worker].each { |name| DemoCluster.ready("deployment/#{name}") }
    tables = DemoCluster.sql("SELECT string_agg(quote_ident(tablename), ', ') FROM pg_tables " \
                             "WHERE schemaname = 'public' AND tablename <> 'schema_migrations'").strip
    DemoCluster.sql("TRUNCATE #{tables}")
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  def say(text) = puts(format("  %3.0f s  %s", now - @began, text))
  def shopify(path) = DemoCluster.get("shopify", "control", path)

  # Sends orders during the block and returns once every webhook was confirmed.
  def traffic(seconds, lose:)
    shopify("orders?rate=#{@rate}&seconds=#{seconds}&lose=#{lose}&seed=#{@random.rand(1 << 30)}")
    @began = now
    yield
    deadline = @began + seconds + PATIENCE
    loop do
      result = JSON.parse(shopify("report"))
      return result.merge("ids" => shopify("confirmed").lines(chomp: true)) if !result["creating"] && result["waiting"].zero?
      raise DemoCluster::Failed, "#{result["waiting"]} webhooks were never confirmed" if now > deadline

      sleep 0.5
    end
  end

  def replace_servers
    sleep 4
    note("Rolling update of the webhook servers")
    DemoCluster.kubectl("rollout", "restart", "deployment/webhook")
    DemoCluster.ready("deployment/webhook")
    say("all three webhook servers replaced")
  end

  def kill_containers
    KILLS.each.with_index(1) do |app, turn|
      wait = @began + (turn * @seconds / (KILLS.size + 1.0)) - now
      sleep wait if wait.positive?
      # The least killed first: Kubernetes makes a container that keeps dying
      # wait longer before each restart.
      running = DemoCluster.pods(app).select { |pod| pod.dig("status", "containerStatuses", 0, "state", "running") }
      pod = running.shuffle(random: @random).min_by { |candidate| candidate.dig("status", "containerStatuses", 0, "restartCount") }
      next say("no #{app} is running, so none was killed") unless pod

      DemoCluster.kill(pod)
      @killed[app] += 1
      note("Killed #{app}")
      say("killed #{pod.dig("metadata", "name")}")
    end
  end

  # Stops the machine dead, with everything on it, and brings it back at the end.
  def lose_machine
    puts "Turning off one of the two machines that run Keystone while #{@rate} orders a second arrive"
    traffic(MACHINE_SECONDS, lose: 0) do
      sleep 5
      gone = %w[webhook worker].sum { |app| DemoCluster.pods(app).count { |pod| pod.dig("spec", "nodeName") == MACHINE } }
      DemoCluster.run("docker", "kill", MACHINE)
      note("Turned off a machine")
      say("turned off #{MACHINE}, which ran #{gone} of the five webhook servers and workers")
      sleep 1 until %w[webhook worker].all? { |app| running_elsewhere(app) >= { "webhook" => 3, "worker" => 2 }.fetch(app) } || now - @began > MACHINE_SECONDS
      say("the other machine runs #{running_elsewhere("webhook")} webhook servers and #{running_elsewhere("worker")} workers")
    end
  ensure
    DemoCluster.run("docker", "start", MACHINE)
    DemoCluster.kubectl("wait", "--for=condition=Ready", "node/#{MACHINE}", "--timeout=120s")
  end

  def running_elsewhere(app)
    DemoCluster.pods(app).count do |pod|
      pod.dig("spec", "nodeName") != MACHINE && pod.dig("status", "containerStatuses", 0, "ready")
    end
  end

  # Marks the moment on the dashboard.
  def note(text) = shopify("note?text=#{URI.encode_www_form_component(text)}")

  def drain
    began = now
    until waiting.zero?
      raise DemoCluster::Failed, "#{waiting} webhooks were not processed within #{PATIENCE} s" if now - began > PATIENCE

      sleep 1
    end
    now - began
  end

  def waiting = DemoCluster.sql("SELECT COUNT(*) FROM inbox WHERE processed = 0 AND parked_at IS NULL").to_i

  def reconcile
    job = "check-#{Time.now.to_i}"
    DemoCluster.kubectl("create", "job", job, "--from=cronjob/reconcile")
    DemoCluster.kubectl("wait", "--for=condition=complete", "job/#{job}", "--timeout=#{PATIENCE}s")
    drain
    DemoCluster.sql("SELECT COUNT(*) FROM transactions WHERE source LIKE 'reconciliation:%'").to_i
  ensure
    DemoCluster.kubectl("delete", "job", job, "--ignore-not-found", "--wait=false") if job
  end

  # Each shop's totals from Keystone's own command, in cents, and its payments.
  def ledger
    payments = DemoCluster.sql("SELECT shop, COUNT(*) FROM transactions GROUP BY shop").lines(chomp: true).to_h { |line| line.split("|") }
    DemoCluster::SHOPS.to_h do |shop|
      totals = JSON.parse(DemoCluster.keystone("bin/shopify-pg-worker", "summary", shop)).fetch("totals")
      raise DemoCluster::Failed, "#{shop} has more than one currency" if totals.size > 1

      sales, refunds, net = (totals.first || {}).values_at("collected", "refunded", "net").map { |amount| amount.to_s.delete(".").to_i }
      [shop, { "payments" => payments[shop].to_i, "sales" => sales, "refunds" => refunds, "net" => net }]
    end
  end

  def compare(phases, repaired)
    stored = DemoCluster.sql("SELECT webhook_id FROM inbox").lines(chomp: true)
    confirmed = phases.values.flat_map { |phase| phase["ids"] }.uniq
    lost = confirmed - stored
    check("every webhook confirmed to Shopify is in the ledger", lost.empty?, "#{count(confirmed.size - lost.size)} of #{count(confirmed.size)}")
    update = phases.fetch("rolling_update")
    check("no webhook failed during the rolling update", retried(update).zero?, "#{count(update["confirmed"])} sent, #{retried(update)} tried again")
    parked = DemoCluster.sql("SELECT COUNT(*) FROM inbox WHERE parked_at IS NOT NULL").to_i
    check("nothing was given up on", parked.zero?, "#{parked} parked")
    ledger.each do |shop, recorded|
      parts = phases.values.map { |phase| phase.dig("expected_cents", shop) || Hash.new(0) }
      expected = recorded.keys.to_h { |key| [key, parts.sum { |totals| totals[key] }] }
      check("#{shop} matches Shopify exactly", recorded == expected,
            "#{count(recorded["payments"])} payments, net #{money(recorded["net"])}#{" but Shopify has #{expected}" if recorded != expected}")
    end
    check("reconciliation found payments whose webhooks were lost", repaired.positive?, "#{count(repaired)} payments")
  end

  def check(name, passed, detail) = @checks << { name: name, passed: passed, detail: detail }

  def report(phases, caught_up, repaired)
    slowest = DemoCluster.sql("SELECT MAX(processed_at - received_at) FROM inbox WHERE processed = 1").to_i
    puts
    @checks.each { |result| puts "#{result[:passed] ? "PASS" : "FAIL"}  #{result[:name]}: #{result[:detail]}" }
    total = ->(key) { phases.values.sum { |phase| phase[key].to_i } }
    { passed: @checks.all? { |result| result[:passed] }, checks: @checks, seed: @seed, orders_per_second: @rate, killed: @killed,
      orders: total["orders"], webhooks_confirmed: total["confirmed"], webhooks_shopify_lost: total["lost_on_purpose"],
      webhooks_repeated: total["repeated_on_purpose"], payments_repaired: repaired,
      caught_up_after_seconds: caught_up.round(1), slowest_to_process_seconds: slowest,
      phases: phases.transform_values do |phase|
        { webhooks: phase["confirmed"], tried_again: retried(phase), answers: phase["attempts"],
          longest_gap_seconds: phase["longest_gap_seconds"], slowest_confirmation_seconds: phase["slowest_confirmation_seconds"] }
      end }
  end

  def retried(phase) = phase["attempts"].sum { |answer, times| answer == "200" ? 0 : times }
  def count(number) = number.to_s.gsub(/(\d)(?=(\d{3})+$)/, '\1,')
  def money(cents) = "$#{count(cents / 100)}.#{format("%02d", cents % 100)}"
end
