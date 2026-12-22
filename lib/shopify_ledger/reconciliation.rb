require "time"
require "set"
require_relative "admin"
require_relative "log"
require_relative "payments"
require_relative "storage"

module ShopifyLedger
  # Repairs missed webhooks by scanning orders updated in a fixed time window.
  #
  # Each window is a durable reconciliation_runs row. A page's orders are fetched
  # worker_concurrency at a time and recorded in one transaction with the next
  # page cursor, so a failed or killed run resumes at the first unrecorded page
  # instead of rescanning the whole window. Resuming
  # is safe: the upper bound is fixed, so an order updated after the failure
  # leaves this window and falls inside the next one (which starts OVERLAP
  # before this window's end).
  class Reconciliation
    FIRST_LOOKBACK = 7 * 24 * 60 * 60
    OVERLAP = 5 * 60

    # After this many tries at a page whose orders all get internal errors, they
    # are left to the workers so that the rest of the window can go on.
    PATIENCE = 5

    Run = Struct.new(:id, :window_start, :window_end, :cursor, :pages, :attempts, :resumed, keyword_init: true)

    # One order's payment entries, or why there are none.
    Fetched = Struct.new(:order_id, :entries, :error, :left_to_workers) do
      # An order with unusable data is set aside. Any other error says nothing
      # about the order, so its page has to be fetched again.
      def answered? = !entries.nil? || error.is_a?(Admin::BadOrder) || error.is_a?(Payments::Error)
      def failed? = !answered? && !left_to_workers
      def internal_error? = error.is_a?(Admin::InternalError)
    end

    # Orders this run set aside because their data could not be recorded, and
    # orders it left to the workers to try again.
    attr_reader :parked_orders, :queued_orders

    # Runs, checkpoints and payments live in the shop's SQLite file by default,
    # or in Postgres::Store. The SQL here is valid in both.
    def initialize(config, clock: -> { Time.now }, store: nil)
      @config = config
      @clock = clock
      @store = store
      @parked_orders = 0
      @queued_orders = 0
    end

    def leftovers = { parked_orders: parked_orders, queued_orders: queued_orders }.reject { |_, count| count.zero? }

    # Returns the shop's checkpoint after finishing any interrupted window and
    # then one fresh window ending now.
    def run(shop)
      return run_with_storage(shop) if @store || !@config.path

      config_path = @config.path
      mode = File.stat(config_path).mode & 0o7777
      with_config_lock(config_path, mode) do |locked|
        @config = Config.read(config_path)
        database = @config.database_for(shop)
        @storage = Storage::Store.new(database)
        checkpoint = run_with_storage(shop)
        if !locked && Config.read(config_path).database_for(shop) != database
          raise Admin::Error, "shop moved to another database during reconciliation; rerun reconcile"
        end
        checkpoint
      end
    end

    private

    def with_config_lock(config_path, mode)
      lock_path = "#{config_path}.lock"
      lock = nil
      begin
        lock = File.open(lock_path, File::RDWR | File::CREAT, mode)
        begin
          File.chmod(mode, lock_path)
        rescue Errno::EPERM
          nil
        end
      rescue Errno::EACCES, Errno::EROFS
        lock&.close
        lock = File.open(lock_path, File::RDONLY) if File.exist?(lock_path)
      end
      return yield(false) unless lock

      begin
        lock.flock(File::LOCK_SH)
        yield(true)
      ensure
        lock.close
      end
    end

    def run_with_storage(shop)
      @storage = @store || Storage::Store.new(@config.database_for(shop))
      admin = Admin.new(@config, shop)
      loop do
        run = open_run(shop)
        next if run == :retry
        return run if run.is_a?(String)

        checkpoint = finish(admin, shop, run)
        return checkpoint unless run.resumed
      end
    end

    def open_run(shop)
      upper = @clock.call.getutc
      now = Time.now.to_i
      @storage.connect do |db|
        @storage.transaction(db) do
          resumable = db.get_first_row(<<~SQL, [now, shop])
            UPDATE reconciliation_runs
            SET status = 'running', attempts = attempts + 1, updated_at = ?, last_error = NULL
            WHERE shop = ? AND status <> 'completed'
            RETURNING id, window_start, window_end, cursor, pages, attempts
          SQL
          next build(resumable, resumed: true) if resumable

          checkpoint = usable_checkpoint(db, shop, upper)
          next checkpoint if checkpoint && Time.iso8601(checkpoint) > upper

          lower = if checkpoint
                    Time.iso8601(checkpoint) - OVERLAP
                  else
                    # A failed first scan has no completed checkpoint. Persist its
                    # start before fetching so an order cannot age out between retries.
                    db.execute(<<~SQL, [shop, (upper - FIRST_LOOKBACK).iso8601])
                      INSERT INTO reconciliation_starts (shop, window_start) VALUES (?, ?)
                      ON CONFLICT (shop) DO NOTHING
                    SQL
                    Time.iso8601(db.get_first_value("SELECT window_start FROM reconciliation_starts WHERE shop = ?", [shop]))
                  end
          row = db.get_first_row(<<~SQL, [shop, lower.utc.iso8601, upper.iso8601, now, now])
            INSERT INTO reconciliation_runs (shop, window_start, window_end, status, started_at, updated_at)
            VALUES (?, ?, ?, 'running', ?, ?)
            ON CONFLICT DO NOTHING
            RETURNING id, window_start, window_end, cursor, pages, attempts
          SQL
          next :retry unless row

          build(row, resumed: false)
        end
      end
    end

    def build(row, resumed:)
      id, window_start, window_end, cursor, pages, attempts = row
      Run.new(id: id, window_start: window_start, window_end: window_end, cursor: cursor, pages: pages,
              attempts: attempts, resumed: resumed)
    end

    def finish(admin, shop, run)
      filter = "updated_at:>='#{run.window_start}' updated_at:<='#{run.window_end}'"
      Log.event("reconciliation_started", shop: shop, run: run.id, window_start: run.window_start,
                                          window_end: run.window_end, resumed_after_pages: run.resumed ? run.pages : nil)
      reconcile_orders(admin, shop, filter, run) unless run.resumed && run.cursor.nil? && run.pages.positive?
      checkpoint = complete(shop, run)
      Log.event("reconciliation_completed", shop: shop, run: run.id, synced_through: checkpoint)
      checkpoint
    rescue StandardError => error
      record_failure(run, error)
      Log.event("reconciliation_failed", shop: shop, run: run.id, error: "#{error.class}: #{error.message}")
      raise
    end

    def reconcile_orders(admin, shop, filter, run)
      cursor = run.cursor
      pages = run.pages
      seen_cursors = Set.new([cursor].compact)
      source = "reconciliation:#{run.id}"
      loop do
        @first_request_of_resume = run.resumed && cursor && pages == run.pages
        order_ids, next_cursor = admin.orders_page(filter, cursor)
        @first_request_of_resume = false
        if next_cursor && !seen_cursors.add?(next_cursor)
          raise Admin::Error, "Admin API repeated a reconciliation page cursor"
        end

        stuck = run.attempts >= PATIENCE && pages == run.pages
        orders = leave_to_workers(fetch_orders(admin, order_ids), stuck: stuck)
        if (failed = orders.find(&:failed?))
          # What did arrive is kept, but the page is not passed.
          record(shop, source, orders.reject(&:failed?))
          raise failed.error
        end

        pages += 1
        save_progress(run, shop, source, orders, pages, next_cursor)
        break unless next_cursor

        cursor = next_cursor
      end
    end

    # When Shopify answers for other orders on the page, an internal error is that
    # one order's trouble. The workers try it again, waiting longer each time, and
    # the page goes on. When it answers for none, the shop itself may be in
    # trouble, so the run fails and is tried again first.
    def leave_to_workers(orders, stuck:)
      return orders unless stuck || orders.any?(&:answered?)

      orders.each { |order| order.left_to_workers = order.internal_error? }
    end

    # Threads only talk to Shopify; the caller alone touches the database. After
    # an outage no further order is started.
    def fetch_orders(admin, order_ids)
      queue = Queue.new
      order_ids.each_with_index { |order_id, index| queue << [order_id, index] }
      queue.close
      orders = Array.new(order_ids.size)
      threads = Array.new([@config.worker_concurrency, order_ids.size].min) do
        Thread.new do
          while (order_id, index = queue.pop)
            orders[index] = fetch_order(admin, order_id)
            queue.clear if orders[index].failed? && !orders[index].internal_error?
          end
        end
      end
      threads.each(&:join)
      orders.compact
    ensure
      threads&.each(&:kill)
    end

    def fetch_order(admin, order_id)
      Fetched.new(order_id, Payments.entries(admin.order_transactions(order_id)), nil)
    rescue StandardError => error
      Fetched.new(order_id, nil, error)
    end

    # Records a fully fetched page and the progress past it together. Pages only
    # move forward, so a concurrent reconciler of the same window cannot move the
    # saved cursor backwards.
    def save_progress(run, shop, source, orders, pages, cursor)
      record(shop, source, orders) do |db|
        db.execute(<<~SQL, [pages, orders.size, cursor, Time.now.to_i, run.id, pages])
          UPDATE reconciliation_runs SET pages = ?, orders = orders + ?, cursor = ?, updated_at = ?
          WHERE id = ? AND pages < ? AND status <> 'completed'
        SQL
      end
    end

    def record(shop, source, orders)
      left_over = []
      @storage.connect do |db|
        @storage.transaction(db) do
          orders.each do |order|
            error = record_order(db, shop, source, order)
            left_over << [order, error] if error
          end
          yield db if block_given?
        end
      end
      left_over.each { |order, error| report(shop, order, error) }
    end

    # Returns nil, or the error for which the order was set aside. The savepoint
    # undoes that order alone, not the rest of its page.
    def record_order(db, shop, source, order)
      error = order.error
      unless error
        db.execute("SAVEPOINT reconciled_order")
        begin
          Payments.apply(db, shop, order.order_id, order.entries, source: source)
        rescue StandardError => error
          raise unless error.is_a?(Payments::Error) || @storage.data_error?(error)

          db.execute("ROLLBACK TO SAVEPOINT reconciled_order")
        end
        db.execute("RELEASE SAVEPOINT reconciled_order")
      end
      add_delivery(db, shop, order, source, error) if error
      error
    end

    # An order that cannot be recorded would fail every later run on the same
    # page, so nothing after it would ever be repaired. It becomes a delivery
    # instead. One with unusable data is parked: status flags it and an operator
    # can retry it. One that Shopify could not answer for is left to the workers.
    def add_delivery(db, shop, order, source, error)
      now = Time.now.to_i
      parked_at = now unless order.left_to_workers
      db.execute(<<~SQL, [shop, "#{source}:#{order.order_id}", order.order_id, now, now, parked_at, error.message.scrub.delete("\u0000")])
        INSERT INTO inbox (shop, webhook_id, topic, order_id, received_at, last_attempt_at, parked_at, last_error, attempts)
        VALUES (?, ?, 'reconciliation', ?, ?, ?, ?, ?, 1)
        ON CONFLICT (shop, webhook_id) DO NOTHING
      SQL
    end

    def report(shop, order, error)
      order.left_to_workers ? @queued_orders += 1 : @parked_orders += 1
      Log.event("reconciliation_order_#{order.left_to_workers ? "queued" : "parked"}",
                shop: shop, order: order.order_id, error: "#{error.class}: #{error.message}")
    end

    def record_failure(run, error)
      # A saved cursor that is refused on its very first reuse may have expired,
      # so the next attempt rescans the window from the first page. An outage
      # says nothing about the cursor. Reapplying pages is idempotent by
      # transaction identity.
      restart = @first_request_of_resume && (!error.is_a?(Admin::Transient) || error.is_a?(Admin::InternalError))
      @storage.connect do |db|
        @storage.transaction(db) do
          db.execute(<<~SQL, [error.message, Time.now.to_i, restart ? 1 : 0, run.pages, restart ? 1 : 0, run.pages, run.id])
            UPDATE reconciliation_runs
            SET status = 'failed', last_error = ?, updated_at = ?,
                cursor = CASE WHEN ? AND pages = ? THEN NULL ELSE cursor END,
                pages = CASE WHEN ? AND pages = ? THEN 0 ELSE pages END
            WHERE id = ? AND status <> 'completed'
          SQL
        end
      end
    rescue StandardError
      # The open run stays 'running' and is resumed by the next attempt. The
      # caller raises the error that made the run fail.
      nil
    end

    # A run made while this machine's clock was ahead leaves a checkpoint in the
    # future. Trusting it would skip every window until that time arrives, so
    # the scan restarts from the last window that had really ended.
    def usable_checkpoint(db, shop, now)
      checkpoint = read_checkpoint(db, shop)
      return checkpoint unless checkpoint && future?(checkpoint, now)

      Log.event("reconciliation_checkpoint_in_future", shop: shop, synced_through: checkpoint)
      db.get_first_value(<<~SQL, [shop, now.iso8601])
        SELECT MAX(window_end) FROM reconciliation_runs WHERE shop = ? AND status = 'completed' AND window_end <= ?
      SQL
    end

    def future?(checkpoint, now) = Time.iso8601(checkpoint) > now + OVERLAP

    def read_checkpoint(db, shop)
      db.get_first_value("SELECT synced_through FROM checkpoints WHERE shop = ?", [shop])
    end

    def complete(shop, run)
      upper = run.window_end
      @storage.connect do |db|
        @storage.transaction(db) do
          db.execute(<<~SQL, [Time.now.to_i, Time.now.to_i, run.id])
            UPDATE reconciliation_runs SET status = 'completed', cursor = NULL, finished_at = ?, updated_at = ?
            WHERE id = ?
          SQL
          current = read_checkpoint(db, shop)
          if current.nil?
            db.execute("INSERT INTO checkpoints (shop, synced_through) VALUES (?, ?)", [shop, upper])
          elsif Time.iso8601(current) >= Time.iso8601(upper) && !future?(current, @clock.call)
            next current
          else
            db.execute("UPDATE checkpoints SET synced_through = ? WHERE shop = ?", [upper, shop])
          end
          db.execute("DELETE FROM reconciliation_starts WHERE shop = ?", [shop])
          upper
        end
      end
    end
  end
end
