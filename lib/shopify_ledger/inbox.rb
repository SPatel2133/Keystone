require_relative "storage"

module ShopifyLedger
  # Stores webhook deliveries with group commit. Requests that arrive while a
  # commit is in progress wait together, and the next transaction stores them
  # all, so one disk sync covers the whole group. A caller returns only after
  # the transaction holding its own delivery has committed.
  class Inbox
    class IdentityConflict < StandardError; end

    # Bounds how long one transaction can hold the write lock.
    MAX_BATCH = 128
    # The sqlite3 gem holds Ruby's global lock during a commit, so requests that
    # arrive meanwhile are parsed only after it. The committing thread therefore
    # pauses while the group is still growing, up to a limit.
    GATHER_STEP = 0.001
    GATHER_LIMIT = 0.01

    Entry = Struct.new(:row, :done, :inserted, :error)

    # With keep_open, one connection serves every group until the file changes.
    # on_group is told how many deliveries each successful commit stored.
    def initialize(storage, keep_open: false, on_group: nil)
      @storage = storage
      @keep_open = keep_open
      @on_group = on_group
      @mutex = Mutex.new
      @finished = ConditionVariable.new
      @pending = []
      @committing = false
    end

    def receive(shop:, webhook_id:, topic:, order_id:, after_commit: nil)
      entry = Entry.new([shop, webhook_id, topic, order_id], false, false, nil)
      @mutex.synchronize { @pending << entry }
      commit_group while lead?(entry)
      raise entry.error.dup if entry.error

      after_commit&.call if entry.inserted
      entry.inserted
    end

    def close
      @db&.close
      @db = nil
    end

    private

    # Waits until the entry is finished (false) or this thread should commit.
    def lead?(entry)
      @mutex.synchronize do
        @finished.wait(@mutex) while @committing && !entry.done
        return false if entry.done

        @committing = true
      end
    end

    def gather
      waited = 0
      size = 0
      while waited < GATHER_LIMIT
        current = @mutex.synchronize { @pending.size }
        return if current == size || current >= MAX_BATCH

        size = current
        sleep GATHER_STEP
        waited += GATHER_STEP
      end
    end

    def commit_group
      batch = []
      failure = RuntimeError.new("commit interrupted")
      gather
      batch = @mutex.synchronize { @pending.shift(MAX_BATCH) }
      write(batch)
      failure = nil
      @on_group&.call(batch.size)
    rescue StandardError => error
      failure = error
    ensure
      @mutex.synchronize do
        batch.each do |entry|
          # Nothing in a failed transaction was stored, whatever each row reported.
          entry.error = failure if failure
          entry.done = true
        end
        @committing = false
        @finished.broadcast
      end
    end

    # Stores one group in a single commit. Postgres::Inbox replaces this.
    def write(batch)
      connect do |db|
        Storage.transaction(db) { batch.each { |entry| store(db, entry) } }
      end
    end

    # Only the committing thread calls this, so the connection is never shared.
    def connect(&block)
      return @storage.connect(&block) unless @keep_open

      if @db && @storage.identity != @identity
        raise Storage::Replaced if @log && @storage.identity("-wal") == @log

        @db.close
        @db = nil
      end
      unless @db
        @db = @storage.open
        @identity = @storage.identity
      end
      yield(@db).tap { @log = @storage.identity("-wal") }
    end

    # A conflicting identity fails only its own request, not the group.
    def store(db, entry)
      db.execute(<<~SQL, [*entry.row, Time.now.to_i])
        INSERT INTO inbox (shop, webhook_id, topic, order_id, received_at) VALUES (?, ?, ?, ?, ?)
        ON CONFLICT (shop, webhook_id) DO NOTHING
      SQL
      entry.inserted = db.changes == 1
      return if entry.inserted

      original = db.get_first_row("SELECT topic, order_id FROM inbox WHERE shop = ? AND webhook_id = ?",
                                  entry.row.first(2))
      entry.error = IdentityConflict.new unless original == entry.row.last(2)
    end
  end
end
