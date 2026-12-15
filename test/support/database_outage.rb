# frozen_string_literal: true

# Makes the database refuse every statement for a stretch of a clock the test controls.
#
# It sits at `with_raw_connection`, which every statement passes through, so code under test
# fails wherever it happens to touch the database rather than only where a test thought to
# stub it.
#
# Inside `with_fake_clock`, on that thread only, `sleep` in anything that includes
# DatabaseRetry advances the clock instead of taking time.
module DatabaseOutage
  REFUSED = "connection to server at \"127.0.0.1\", port 5432 failed: Connection refused"

  module Adapter
    def with_raw_connection(...)
      raise DatabaseOutage.error, REFUSED if DatabaseOutage.down?

      super
    end
  end

  module Sleeper
    def sleep(seconds)
      DatabaseOutage.active? ? DatabaseOutage.advance(seconds) : super
    end
  end

  module Clock
    def monotonic_now
      DatabaseOutage.active? ? DatabaseOutage.now : super
    end
  end

  class << self
    attr_reader :now, :error

    def active? = @thread == Thread.current

    def down? = active? && !@until.nil? && now < @until

    def advance(seconds)
      @now += seconds
    end

    # The database refuses connections from this moment for `seconds`.
    def start(seconds, error: ActiveRecord::ConnectionNotEstablished)
      @error = error
      @until = now + seconds
    end

    def with_fake_clock
      @now = 0.0
      @until = nil
      @thread = Thread.current
      yield
    ensure
      @thread = @until = nil
    end
  end

  ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.prepend(Adapter)
  DatabaseRetry.prepend(Sleeper)
  DatabaseRetry.singleton_class.prepend(Clock)
end
