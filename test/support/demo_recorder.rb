require "digest"
require "json"
require "tmpdir"
require_relative "power_loss"
require_relative "shopify_scenarios"

# Runs real crashes, a lost webhook and simulated power cuts, and returns what
# the ledger held at each step for the page in docs/demo. Every scenario checks
# itself, so a recording that does not recover raises instead of being saved.
module DemoRecorder
  extend self
  include ShopifyFixture

  PAYMENTS = { ShopifyFixture::SALE => "sale", ShopifyFixture::REFUND => "refund" }.freeze

  def record
    ENV["SHOPIFY_LEDGER_ALLOW_HTTP_LOOPBACK"] = "1"
    { crashes: [killed_before_reply, killed_around_save("before_commit"), killed_around_save("after_commit")],
      missed: missed_webhook, power: power_cuts }
  end

  def killed_before_reply
    ShopifyFixture.run do |run|
      ShopifyScenarios.seed_payment(run)
      steps = [step(run, "start")]
      run.admin.order([ShopifyScenarios.sale, ShopifyScenarios.refund])
      signal = run.with_endpoint(seam: "after_commit_before_ack") do |waiter|
        begin
          run.deliver("refund-notice", topic: "refunds/create")
          raise "the server replied instead of being killed"
        rescue EOFError, Errno::ECONNRESET, Errno::EPIPE
          waiter.join(5) or raise "the server was not killed"
          waiter.value.termsig
        end
      end
      steps << step(run, "killed")
      run.with_endpoint { ShopifyScenarios.equal(200, run.deliver("refund-notice", topic: "refunds/create"), "resend") }
      steps << step(run, "resent")
      run.worker
      steps << step(run, "recovered")
      finish("before_reply", signal, steps)
    end
  end

  def killed_around_save(seam)
    ShopifyFixture.run do |run|
      ShopifyScenarios.seed_payment(run)
      steps = [step(run, "start")]
      run.admin.order([ShopifyScenarios.sale, ShopifyScenarios.refund])
      run.with_endpoint { ShopifyScenarios.equal(200, run.deliver("refund-notice", topic: "refunds/create"), "refund webhook") }
      steps << step(run, "received")
      _stdout, _stderr, status = run.command("test/support/shopify-worker-with-hooks", "--once", seam: seam)
      steps << step(run, "killed")
      restarted = run.worker.fetch("status")
      steps << step(run, "recovered").merge(worker: restarted)
      finish(seam, status.termsig, steps)
    end
  end

  def missed_webhook
    ShopifyFixture.run do |run|
      ShopifyScenarios.seed_payment(run)
      steps = [step(run, "start")]
      run.admin.order([ShopifyScenarios.sale, ShopifyScenarios.refund])
      steps << step(run, "missed")
      run.admin.page([ORDER])
      run.reconcile
      steps << step(run, "recovered")
      raise "the refund notice arrived after all" unless steps.last[:inbox].size == 1

      finish("missed", nil, steps)
    end
  end

  def power_cuts(orders: 12)
    ShopifyFixture.run do |run|
      recording = PowerLoss.record(run, orders: orders)
      cuts = Dir.mktmpdir do |directory|
        recording.cuts.sort_by { |offset, garbage| [offset, garbage ? 1 : 0] }.map do |offset, garbage|
          state, integrity = recording.recover(directory, offset, garbage)
          expected = recording.expected(offset)
          raise "a cut at byte #{offset} did not recover" unless state == expected.state && integrity == "ok"

          [offset, garbage ? 1 : 0, recording.points.index(expected)]
        end
      end
      states = recording.points.map do |point|
        amounts = point.state[:transactions].map { |_id, amount| BigDecimal(amount) }
        { flushed: point.flushed, webhooks: point.state[:inbox].size, payments: amounts.size,
          total: ShopifyLedger::Payments.format_decimal(amounts.sum(BigDecimal("0"))) }
      end
      { log_bytes: recording.log.bytesize, states: states, cuts: cuts }
    end
  end

  def step(run, label)
    rows = run.snapshot
    { label: label,
      inbox: rows.fetch("inbox").map { |_shop, id, _order, processed| { id: id, done: processed == 1 } },
      payments: rows.fetch("transactions").map { |_shop, id, _currency, _kind, amount| { kind: PAYMENTS.fetch(id), amount: amount } },
      total: run.summary.fetch("totals").first.fetch("net") }
  end

  def finish(id, signal, steps)
    raise "#{id} ended at #{steps.last[:total]}" unless steps.last[:total] == "75.00" && steps.last[:payments].size == 2
    raise "#{id} was not killed" unless signal == Signal.list.fetch("KILL") || (signal.nil? && id == "missed")

    { id: id, signal: signal, steps: steps }.compact
  end
end
