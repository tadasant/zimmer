# Concern for retrying database operations that fail due to database connection issues
# Supports PostgreSQL connection and lock errors
module DatabaseRetry
  extend ActiveSupport::Concern

  # Exception types that should trigger a retry.
  #
  # `ActiveRecord::ConnectionFailed` is the shape a connection that dies *while a
  # statement is in flight* takes — a Postgres restart, a managed-cluster failover,
  # an admin disconnect. It is a sibling of `ConnectionNotEstablished`, not a
  # descendant (`ConnectionFailed < QueryAborted < StatementInvalid`), so it has to
  # be named explicitly. Name that class and not its parent: `QueryAborted` also
  # covers `StatementTimeout`, `QueryCanceled` and `AdapterTimeout`, which say the
  # database is alive and the query was too slow. Those must keep propagating —
  # `ApplicationJob` already has `retry_on ActiveRecord::StatementTimeout`, and
  # swallowing them here would spend two more timeouts in-process before it ever
  # saw one. See #779.
  #
  # This is the canonical list for both helpers — `ControllerDatabaseRetry` points
  # its own constant at this one rather than keeping a copy.
  RETRYABLE_EXCEPTIONS = [
    defined?(PG::ConnectionBad) ? PG::ConnectionBad : nil,
    defined?(PG::UnableToSend) ? PG::UnableToSend : nil,
    ActiveRecord::ConnectionNotEstablished,
    ActiveRecord::ConnectionFailed,
    ActiveRecord::Deadlocked
  ].compact.freeze

  # The database went away, as opposed to being busy or the pool being full. A failed
  # session stores the class by name in `exception_class`, so the concrete classes are
  # listed: `DatabaseConnectionError` is what a refused connection raises when the
  # message names the host.
  LOST_CONNECTION_CLASS_NAMES = %w[
    PG::ConnectionBad
    PG::UnableToSend
    ActiveRecord::ConnectionNotEstablished
    ActiveRecord::DatabaseConnectionError
    ActiveRecord::ConnectionFailed
  ].freeze

  # How long, in seconds, a supervised turn waits for a database that has gone away. A
  # managed Postgres restart refuses connections for seconds; this covers a minute with
  # margin.
  OUTAGE_BUDGET = 90

  # Cap on the backoff while waiting, so a turn picks up soon after the database returns.
  OUTAGE_MAX_DELAY = 5

  # One thread's view of a database outage.
  #
  # The budget belongs to the outage, not to the call: it starts at the first failure and
  # is handed back by the next block that succeeds. Nested retries, or a run of them in an
  # error path, share one wait instead of each taking their own.
  class Outage
    # @return [Boolean] true when waiting for the database is still worth it
    def outlast?(error)
      return false unless DatabaseRetry.lost_connection?(error)
      # A lost transaction cannot be resumed on a new connection, however long we wait.
      return false if ActiveRecord::Base.connection_pool.active_connection&.current_transaction&.joinable?

      @began_at ||= DatabaseRetry.monotonic_now
      DatabaseRetry.monotonic_now - @began_at < OUTAGE_BUDGET
    end

    def over!
      @began_at = nil
    end
  end

  class << self
    # @return [Boolean] false for pool exhaustion, which inherits from
    #   `ConnectionNotEstablished` but says the database is up (#708)
    def lost_connection?(error)
      LOST_CONNECTION_CLASS_NAMES.include?(error.class.name)
    end

    # Give every `with_db_retry` on this thread the outage budget for the block.
    #
    # For supervising an agent turn and nothing else: the agent process does not need the
    # database, so giving up early destroys work that was never in danger. A web request
    # must not hold its thread this long.
    def outlast_outages
      previous = Thread.current[:zimmer_database_outage]
      Thread.current[:zimmer_database_outage] = previous || Outage.new
      yield
    ensure
      Thread.current[:zimmer_database_outage] = previous
    end

    # A thread that runs entirely under `outlast_outages`, which does not reach threads
    # started inside it.
    def outage_tolerant_thread(&block)
      Thread.new { outlast_outages(&block) }
    end

    def current_outage
      Thread.current[:zimmer_database_outage]
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end

  # Retry database operations with exponential backoff when encountering lock/connection errors
  #
  # Recovery is Active Record's job, not ours: the adapter verifies a connection it
  # is not confident about and reconnects it on the thread that owns it
  # (`with_raw_connection` → `verify!` → `reconnect!`), so re-running the block is
  # all this helper has to do.
  #
  # Reconnecting by hand would be actively harmful. `ActiveRecord::ConnectionTimeoutError`
  # (the pool is full) inherits from `ActiveRecord::ConnectionNotEstablished` (this
  # connection is broken), so a reconnect keyed on the parent class fires on
  # exhaustion: `ActiveRecord::Base.connection` leases a *sticky* connection out of
  # an already empty pool, and on a GoodJob thread it tears down the Postgres
  # session holding that job's advisory lock. See #708.
  #
  # Inside `DatabaseRetry.outlast_outages`, a lost connection is retried until
  # OUTAGE_BUDGET has passed as well. Everything else, pool exhaustion included, keeps
  # the attempt limit.
  #
  # @param max_attempts [Integer] Maximum number of retry attempts (default: 3)
  # @param base_delay [Float] Base delay in seconds for exponential backoff (default: 0.5)
  # @yield The database operation to retry
  # @raise The original exception if all retry attempts are exhausted
  def with_db_retry(max_attempts: 3, base_delay: 0.5)
    attempts = 0
    outage = DatabaseRetry.current_outage
    begin
      attempts += 1
      result = yield
      outage&.over!
      result
    rescue *RETRYABLE_EXCEPTIONS => e
      outlasting = outage&.outlast?(e)
      if attempts < max_attempts || outlasting
        delay = base_delay * (2 ** (attempts - 1)) # Exponential backoff: 0.5s, 1s, 2s
        delay = [ delay, OUTAGE_MAX_DELAY ].min if outlasting
        limit = outlasting ? "until #{OUTAGE_BUDGET}s have passed" : max_attempts
        Rails.logger.warn "Database error, retrying in #{delay}s (attempt #{attempts}/#{limit}) - #{e.message}"
        sleep delay
        retry
      else
        Rails.logger.error "Database error after #{attempts} attempts, giving up - #{e.message}"
        raise
      end
    end
  end

  # Helper to create a log with retry logic
  # This is a convenience method for the common pattern of creating logs
  #
  # @param session [Session] The session to create the log for
  # @param content [String] The log content
  # @param level [String] The log level (default: "info")
  def create_log_with_retry(session, content, level: "info")
    with_db_retry do
      session.logs.create!(content: content, level: level)
    end
  end
end
