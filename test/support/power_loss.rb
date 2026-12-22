require "fileutils"
require "tmpdir"
require_relative "shopify_fixture"
%w[config inbox payments storage worker].each { |name| require_relative "../../lib/shopify_ledger/#{name}" }

# Simulates losing power. Everything flushed survives; the write-ahead log can
# end at any later byte, with garbage after it. Used by power_loss_test.rb and
# by bin/record-demo.
module PowerLoss
  LOG_HEADER = 32
  FRAME = 24 + 4096

  # What the ledger held after an acknowledged step, and how much log was flushed by then.
  Point = Struct.new(:flushed, :state)
  Recording = Struct.new(:original, :log, :points, keyword_init: true) do
    # Every frame boundary, plus a random byte inside each frame, with and without garbage after it.
    def cuts(seed: 1)
      random = Random.new(seed)
      frames = (log.bytesize - LOG_HEADER) / FRAME
      cuts = (0..frames).flat_map do |frame|
        boundary = LOG_HEADER + (frame * FRAME)
        [[boundary, false], [boundary + random.rand(1...FRAME), false], [boundary + random.rand(1...FRAME), true]]
      end
      cuts.select { |offset, _| offset <= log.bytesize } + [[0, false], [random.rand(1...LOG_HEADER), false]]
    end

    def expected(offset) = points.reverse.find { |point| point.flushed <= offset }

    # Opens the ledger as it would be found after the cut.
    def recover(directory, offset, garbage)
      path = File.join(directory, "after.sqlite3")
      FileUtils.rm_f(["#{path}-wal", "#{path}-shm"])
      File.binwrite(path, original)
      File.binwrite("#{path}-wal", log.byteslice(0, offset) + (garbage ? Random.bytes(FRAME) : ""))
      SQLite3::Database.new(path) do |db|
        db.execute("PRAGMA synchronous = OFF")
        return [PowerLoss.state(db), db.get_first_value("PRAGMA integrity_check")]
      end
    end
  end

  def self.state(db)
    { inbox: db.execute("SELECT webhook_id, processed FROM inbox ORDER BY id"),
      transactions: db.execute("SELECT transaction_id, amount FROM transactions ORDER BY transaction_id"),
      payment_events: db.execute("SELECT transaction_id, status FROM payment_events ORDER BY transaction_id") }
  end

  # Runs webhooks and worker steps on one ledger, noting the flushed log size
  # after each. Two of every three steps receive a webhook, one records a payment.
  def self.record(run, orders:)
    config = ShopifyLedger::Config.read(run.instance_variable_get(:@config_path))
    storage = ShopifyLedger::Storage.new(run.database)
    observer = storage.open
    observer.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    original = File.binread(run.database)
    log = "#{run.database}-wal"
    inbox = ShopifyLedger::Inbox.new(storage, keep_open: true)
    worker = ShopifyLedger::Worker.new(config)
    points = [Point.new(0, state(observer))]
    note = -> { points << Point.new(File.size(log), state(observer)) }
    orders.times do |index|
      gid = "gid://shopify/Order/#{1000 + index}"
      run.admin.order([ShopifyFixture.transaction("gid://shopify/OrderTransaction/#{index + 1}", "SALE", "#{index}.25")], id: gid)
      stored = inbox.receive(shop: ShopifyFixture::ALPHA, webhook_id: "w#{index + 1}", topic: "orders/updated", order_id: gid)
      raise "webhook #{index + 1} was not stored" unless stored

      note.call
      next unless index.odd?
      raise "the worker did not record a payment" unless worker.run_once == "processed"

      note.call
    end
    raise "a checkpoint moved changes out of the log" unless original == File.binread(run.database)

    Recording.new(original: original, log: File.binread(log), points: points)
  ensure
    observer&.close
  end
end
