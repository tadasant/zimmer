# frozen_string_literal: true

# Makes the suite's MemoryStores encode entries the way the deployed cache does.
#
# MemoryStore keeps whatever object it is given, so a test that swaps one in for the
# :null_store would pass while caching a value SignedCacheCoder refuses, and production
# would raise on the write. With the same coder here, that test fails instead.
module ProductionCacheCoder
  def initialize(options = nil)
    super({ coder: SignedCacheCoder.new }.merge(options || {}))
  end
end

ActiveSupport::Cache::MemoryStore.prepend(ProductionCacheCoder)
