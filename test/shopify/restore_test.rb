require "minitest/autorun"
require_relative "../../lib/event_consumer/bundle"
require_relative "../../lib/shopify_ledger/restore"
require_relative "../support/shopify_scenarios"

class ShopifyRestoreTest < Minitest::Test
  include ShopifyFixture

  def path(run, name) = File.join(File.dirname(run.database), name)

  # A ledger with one sale, its backup, then a refund recorded after the backup.
  def with_backup
    ShopifyFixture.run do |run|
      ShopifyScenarios.seed_payment(run)
      run.json("bin/shopify-backup", "backup.sqlite3")
      run.admin.order([ShopifyScenarios.sale, ShopifyScenarios.refund])
      run.with_endpoint { assert_equal 200, run.deliver("refund-notice", topic: "refunds/create") }
      run.worker
      assert_equal ShopifyScenarios::AFTER, run.summary
      yield run
    end
  end

  def refused(run, backup = "backup.sqlite3")
    stdout, stderr, status = run.command("bin/shopify-restore", backup)
    assert_equal 1, status.exitstatus
    assert_empty stdout
    assert_empty Dir.glob("#{run.database}.{restoring,before-restore}-*"), "nothing is left behind"
    stderr
  end

  def test_restore_replaces_the_ledger_keeps_the_old_one_and_reconciliation_repairs_the_gap
    with_backup do |run|
      report = run.json("bin/shopify-restore", "backup.sqlite3")
      assert_equal ShopifyScenarios::BEFORE, run.summary
      assert_equal ShopifyScenarios::BEFORE.fetch("totals"), report.fetch("totals").fetch(ALPHA)
      kept = SQLite3::Database.new(report.fetch("previous_ledger")) { |db| break db.execute("SELECT kind FROM transactions ORDER BY kind") }
      assert_equal [["REFUND"], ["SALE"]], kept
      run.admin.page([ORDER])
      run.reconcile
      assert_equal ShopifyScenarios::AFTER, run.summary
    end
  end

  def test_restore_refuses_while_the_server_or_a_reconciliation_is_running
    with_backup do |run|
      run.with_endpoint do
        assert_equal 200, run.deliver("keeps-the-file-open")
        assert_match(/the ledger is in use/, refused(run))
        assert_equal 200, run.deliver("still-accepted")
      end
      File.open("#{path(run, "config.json")}.lock", File::RDWR | File::CREAT) do |lock|
        lock.flock(File::LOCK_SH)
        assert_match(/a reconciliation or shop move is running/, refused(run))
      end
      assert_equal ShopifyScenarios::AFTER, run.summary
    end
  end

  def test_restore_refuses_files_that_are_not_a_usable_backup
    with_backup do |run|
      File.write(path(run, "text.sqlite3"), "not a database" * 100)
      SQLite3::Database.new(path(run, "other.sqlite3")) { |db| db.execute("CREATE TABLE notes (body TEXT)") }
      FileUtils.cp(path(run, "backup.sqlite3"), path(run, "live-copy.sqlite3"))
      File.write(path(run, "live-copy.sqlite3-wal"), "")
      { "missing.sqlite3" => /not found/, "text.sqlite3" => /cannot be read/, "other.sqlite3" => /schema does not match/,
        "live-copy.sqlite3" => /write-ahead log beside it/, run.database => /that is the live ledger/ }.each do |file, message|
        assert_match message, refused(run, file)
      end
      assert_equal ShopifyScenarios::AFTER, run.summary
    end
  end

  def test_restore_replaces_a_damaged_ledger_and_keeps_its_files
    with_backup do |run|
      File.write(run.database, "damaged" * 500)
      File.write("#{run.database}-wal", "old log")
      kept = run.json("bin/shopify-restore", "backup.sqlite3").fetch("previous_ledger")
      assert_equal ShopifyScenarios::BEFORE, run.summary
      assert_equal ["damaged" * 500, "old log"], [File.read(kept), File.read("#{kept}-wal")]
    end
  end

  # Copying a backup into place by hand leaves the old log beside it.
  def test_the_server_refuses_a_ledger_that_was_swapped_by_hand
    with_backup do |run|
      run.with_endpoint do
        assert_equal 200, run.deliver("before")
        FileUtils.cp(path(run, "backup.sqlite3"), path(run, "swap.sqlite3"))
        File.rename(path(run, "swap.sqlite3"), run.database)
        assert_equal 503, run.deliver("after")
        # Removing the old log too completes the swap, and the server carries on.
        FileUtils.rm_f(%w[-wal -shm].map { |suffix| "#{run.database}#{suffix}" })
        assert_equal 200, run.deliver("after")
      end
      assert_equal %w[after sale-notice], run.read("SELECT webhook_id FROM inbox").flatten.sort
    end
  end

  def test_reports_can_read_a_backup_on_read_only_storage
    with_backup do |run|
      FileUtils.mkdir(path(run, "archive"))
      FileUtils.mv(path(run, "backup.sqlite3"), path(run, "archive/shopify.sqlite3"))
      File.chmod(0o444, path(run, "archive/shopify.sqlite3"))
      File.chmod(0o555, path(run, "archive"))
      settings = JSON.parse(File.read(path(run, "config.json")))
      File.write(path(run, "config.json"), JSON.generate(settings.merge("database" => path(run, "archive/shopify.sqlite3"))))
      assert_equal ShopifyScenarios::BEFORE, run.summary
      assert_equal 1, run.json("bin/shopify-audit", ALPHA).fetch("transactions").size
    ensure
      File.chmod(0o755, path(run, "archive"))
    end
  end
end
