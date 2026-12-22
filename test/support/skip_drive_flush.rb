# Loaded only by the test suite and the fuzzer. The ledger asks macOS to flush
# the drive's own cache on every commit, which makes the suite several times
# slower. Tests that kill processes do not need that flush: whatever a killed
# process wrote, the operating system still has. Every other setting stays as in
# production, power_loss_test.rb checks the real ones, and benchmarks never load
# this file.
module ShopifyLedger
  class Storage
    singleton_class.prepend(Module.new do
      def make_durable(db)
        super
        db.execute("PRAGMA fullfsync = OFF")
        db.execute("PRAGMA checkpoint_fullfsync = OFF")
      end
    end)
  end
end
