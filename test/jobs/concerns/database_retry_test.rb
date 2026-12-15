# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# Unit coverage for DatabaseRetry#with_db_retry.
#
# The invariant under test is #708: a pool-exhaustion error is retried, and
# nothing is reconnected. `ActiveRecord::ConnectionTimeoutError` inherits from
# `ActiveRecord::ConnectionNotEstablished`, so a reconnect keyed on the parent
# class fires on "the pool is full" — leasing a *sticky* connection out of an
# already empty pool, blocking for another checkout_timeout, and raising from
# inside the rescue so the remaining retries never run.
class DatabaseRetryTest < ActiveSupport::TestCase
  # Minimal host exercising the concern in isolation, mirroring how
  # AgentSessionJob / LogBuffer include it. Overriding Kernel#sleep records the
  # backoff schedule instead of taking it, so the retry budget can be asserted
  # without the example paying 1.5s.
  class Host
    include DatabaseRetry

    attr_reader :delays

    def initialize
      @delays = []
    end

    def sleep(seconds)
      @delays << seconds
    end
  end

  setup { @host = Host.new }

  test "a pool-exhaustion error reaches the rescue as a ConnectionNotEstablished" do
    # The premise the fix rests on, asserted against the Active Record actually
    # pinned in Gemfile.lock rather than taken on trust.
    assert_kind_of ActiveRecord::ConnectionNotEstablished,
                   ActiveRecord::ConnectionTimeoutError.new("pool is full")
    assert_includes DatabaseRetry::RETRYABLE_EXCEPTIONS, ActiveRecord::ConnectionNotEstablished
  end

  test "pool exhaustion does not lease a sticky connection or reconnect" do
    # ActiveRecord::Base.connection is lease_connection — the sticky checkout the
    # helper must not make while the pool is exhausted.
    ActiveRecord::Base.expects(:connection).never
    ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.any_instance.expects(:reconnect!).never

    attempts = 0
    assert_raises(ActiveRecord::ConnectionTimeoutError) do
      @host.with_db_retry do
        attempts += 1
        raise ActiveRecord::ConnectionTimeoutError,
              "could not obtain a connection from the pool within 5.000 seconds; all pooled connections were in use"
      end
    end

    assert_equal 3, attempts, "the full retry budget should be spent on the block, not inside the rescue"
    assert_equal [ 0.5, 1.0 ], @host.delays, "exponential backoff should still be applied between attempts"
  end

  test "pool exhaustion that clears is recovered by retrying alone" do
    attempts = 0
    result = @host.with_db_retry do
      attempts += 1
      raise ActiveRecord::ConnectionTimeoutError, "all pooled connections were in use" if attempts < 3

      :ok
    end

    assert_equal :ok, result
    assert_equal 3, attempts
    assert_equal [ 0.5, 1.0 ], @host.delays
  end

  test "a genuinely broken connection is still retried" do
    # Belt and braces: PG::ConnectionBad is not a ConnectionNotEstablished, so this
    # shape never took the reconnect branch even before #708. The expectation is
    # here so the whole retryable list is covered by the same rule.
    ActiveRecord::Base.expects(:connection).never

    attempts = 0
    result = @host.with_db_retry do
      attempts += 1
      raise PG::ConnectionBad, "PQconsumeInput() server closed the connection unexpectedly" if attempts == 1

      :recovered
    end

    assert_equal :recovered, result
    assert_equal 2, attempts
    assert_equal [ 0.5 ], @host.delays
  end

  test "Active Record heals a genuinely dead connection with no manual reconnect" do
    # This one pins *upstream* behaviour, not ours, and is here because the whole
    # case for not reconnecting by hand rests on it: recovery from a genuinely lost
    # connection must not quietly regress. Expect to revisit it on a Rails upgrade.
    #
    # Proven against a real Postgres session with ActiveRecord::Base.connection
    # forbidden — so any recovery observed here can only have come from the adapter
    # itself (with_raw_connection -> verify! -> reconnect!).
    #
    # The adapter is built standalone rather than through a pool: the suite's
    # transactional fixtures pin every pool that gets established during a test,
    # and a pinned connection is deliberately unrecoverable.
    adapter = ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.new(
      ActiveRecord::Base.connection_db_config.configuration_hash
    )

    begin
      # Terminate that backend from another session, the way a Postgres restart or
      # an admin disconnect does: the client-side handle survives, the server-side
      # session does not.
      terminate_backend_of(adapter)

      ActiveRecord::Base.expects(:connection).never

      # The statement that discovers the dead session still fails...
      assert_raises(ActiveRecord::ConnectionFailed) { adapter.select_value("SELECT 1") }

      # ...and the adapter has reconnected itself by the next one.
      assert_equal 1, adapter.select_value("SELECT 1").to_i
    ensure
      adapter.disconnect!
    end
  end

  test "a deadlock is retried without touching the connection" do
    ActiveRecord::Base.expects(:connection).never

    attempts = 0
    result = @host.with_db_retry do
      attempts += 1
      raise ActiveRecord::Deadlocked, "deadlock detected" if attempts == 1

      :ok
    end

    assert_equal :ok, result
    assert_equal 2, attempts
    assert_equal [ 0.5 ], @host.delays
  end

  test "max_attempts and base_delay overrides drive the budget and the backoff" do
    attempts = 0
    assert_raises(ActiveRecord::ConnectionTimeoutError) do
      @host.with_db_retry(max_attempts: 4, base_delay: 0.1) do
        attempts += 1
        raise ActiveRecord::ConnectionTimeoutError, "all pooled connections were in use"
      end
    end

    assert_equal 4, attempts
    assert_equal [ 0.1, 0.2, 0.4 ], @host.delays
  end

  test "a non-retryable error is not retried" do
    attempts = 0
    assert_raises(ArgumentError) do
      @host.with_db_retry do
        attempts += 1
        raise ArgumentError, "not a connection problem"
      end
    end

    assert_equal 1, attempts
    assert_empty @host.delays
  end

  # #779: a connection that dies mid-statement is the common shape of a Postgres
  # restart, a failover or an admin disconnect, and Active Record reports it as
  # ActiveRecord::ConnectionFailed — a *sibling* of ConnectionNotEstablished, not a
  # descendant, so it only reaches the rescue because it is named on the list.
  test "a connection that dies mid-statement is not a ConnectionNotEstablished" do
    # The premise the fix rests on, asserted against the Active Record pinned in
    # Gemfile.lock rather than taken on trust.
    refute_kind_of ActiveRecord::ConnectionNotEstablished,
                   ActiveRecord::ConnectionFailed.new("PQconsumeInput() FATAL: terminating connection")
    assert_kind_of ActiveRecord::QueryAborted,
                   ActiveRecord::ConnectionFailed.new("PQconsumeInput() FATAL: terminating connection")
    assert_includes DatabaseRetry::RETRYABLE_EXCEPTIONS, ActiveRecord::ConnectionFailed
  end

  test "a connection that dies mid-statement is retried" do
    ActiveRecord::Base.expects(:connection).never

    attempts = 0
    result = @host.with_db_retry do
      attempts += 1
      if attempts == 1
        raise ActiveRecord::ConnectionFailed,
              "PQconsumeInput() FATAL:  terminating connection due to administrator command"
      end

      :recovered
    end

    assert_equal :recovered, result
    assert_equal 2, attempts
    assert_equal [ 0.5 ], @host.delays
  end

  # The constraint the narrow class buys, and the reason the list names
  # ConnectionFailed rather than its parent: QueryAborted also covers the timeouts,
  # which say the database is alive and the query was merely too slow. Retrying
  # those spends the timeout over again in-process instead of letting
  # ApplicationJob's `retry_on ActiveRecord::StatementTimeout` back off properly.
  [ ActiveRecord::StatementTimeout, ActiveRecord::QueryCanceled, ActiveRecord::AdapterTimeout ].each do |aborted_class|
    test "#{aborted_class}, a QueryAborted sibling of ConnectionFailed, is still not retried" do
      assert_kind_of ActiveRecord::QueryAborted, aborted_class.new("timed out"),
                     "this pins the narrow class only if it really shares ConnectionFailed's parent"

      attempts = 0
      assert_raises(aborted_class) do
        @host.with_db_retry do
          attempts += 1
          raise aborted_class, "timed out"
        end
      end

      assert_equal 1, attempts, "a timeout must propagate on the first attempt"
      assert_empty @host.delays
    end
  end

  test "a lock wait timeout is still not retried" do
    # LockWaitTimeout descends straight from StatementInvalid rather than through
    # QueryAborted, so this widening could not have reached it — asserted anyway,
    # because lock contention is handled by name elsewhere in the app (Trigger and
    # SessionsController both rescue it) and the helper must not start absorbing it.
    refute_kind_of ActiveRecord::QueryAborted, ActiveRecord::LockWaitTimeout.new("lock wait")

    attempts = 0
    assert_raises(ActiveRecord::LockWaitTimeout) do
      @host.with_db_retry do
        attempts += 1
        raise ActiveRecord::LockWaitTimeout, "lock wait"
      end
    end

    assert_equal 1, attempts
    assert_empty @host.delays
  end

  test "the two retry helpers rescue exactly the same exceptions" do
    # ControllerDatabaseRetry references this list rather than copying it. assert_same
    # rather than assert_equal on purpose: an equal-but-separate array would mean
    # someone reintroduced the copy, which is the drift this guards against.
    assert_same DatabaseRetry::RETRYABLE_EXCEPTIONS,
                ControllerDatabaseRetry::RETRYABLE_EXCEPTIONS
  end

  test "with_db_retry recovers a real terminated Postgres backend" do
    # The end-to-end proof for #779, against a real server: kill the backend from
    # another session, then run a statement through the helper. Attempt 1 hits the
    # dead backend and raises ConnectionFailed; the adapter reconnects itself and
    # attempt 2 succeeds.
    #
    # Standalone adapter rather than a pooled connection for the same reason as the
    # upstream-behaviour test above: transactional fixtures pin every pool
    # connection, and a pinned connection is deliberately unrecoverable.
    adapter = ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.new(
      ActiveRecord::Base.connection_db_config.configuration_hash
    )

    begin
      terminate_backend_of(adapter)

      ActiveRecord::Base.expects(:connection).never

      attempts = 0
      result = @host.with_db_retry do
        attempts += 1
        adapter.select_value("SELECT 1").to_i
      end

      assert_equal 1, result
      assert_equal 2, attempts, "attempt 1 should hit the dead backend, attempt 2 should succeed"
      assert_equal [ 0.5 ], @host.delays
    ensure
      adapter.disconnect!
    end
  end

  test "a connection death that outlives the budget still raises" do
    # The other half of the mid-flight case: a failover that lasts longer than
    # 0.5s + 1s of backoff. The helper spends its attempts and re-raises rather
    # than returning something the caller would mistake for success.
    attempts = 0
    error = assert_raises(ActiveRecord::ConnectionFailed) do
      @host.with_db_retry do
        attempts += 1
        raise ActiveRecord::ConnectionFailed, "PQconsumeInput() FATAL:  terminating connection"
      end
    end

    assert_equal 3, attempts
    assert_equal [ 0.5, 1.0 ], @host.delays
    assert_match(/terminating connection/, error.message)
  end

  # --- Outliving an outage (#1801) ---

  test "a lost connection is retried for a minute while outlasting an outage, with capped waits" do
    host = host_on_a_clock

    result = DatabaseRetry.outlast_outages do
      host.with_db_retry { host.delays.sum < 60 ? refuse_connection : :back }
    end

    assert_equal :back, result
    assert_equal DatabaseRetry::OUTAGE_MAX_DELAY, host.delays.max
  end

  test "an outage longer than the budget still raises, and later calls do not wait it out again" do
    host = host_on_a_clock

    DatabaseRetry.outlast_outages do
      assert_raises(ActiveRecord::ConnectionNotEstablished) { host.with_db_retry { refuse_connection } }
      assert_in_delta DatabaseRetry::OUTAGE_BUDGET, host.delays.sum, DatabaseRetry::OUTAGE_MAX_DELAY

      host.delays.clear
      assert_raises(ActiveRecord::ConnectionNotEstablished) { host.with_db_retry { refuse_connection } }
      assert_equal [ 0.5, 1.0 ], host.delays
    end
  end

  test "pool exhaustion and deadlocks keep the attempt limit while outlasting an outage" do
    [ ActiveRecord::ConnectionTimeoutError, ActiveRecord::Deadlocked ].each do |error|
      host = host_on_a_clock
      DatabaseRetry.outlast_outages do
        assert_raises(error) { host.with_db_retry { raise error, "busy" } }
      end
      assert_equal [ 0.5, 1.0 ], host.delays, error.name
    end
  end

  test "a connection lost inside a transaction keeps the attempt limit" do
    host = host_on_a_clock
    DatabaseRetry.outlast_outages do
      ActiveRecord::Base.transaction(requires_new: true) do
        assert_raises(ActiveRecord::ConnectionNotEstablished) { host.with_db_retry { refuse_connection } }
      end
    end
    assert_equal [ 0.5, 1.0 ], host.delays
  end

  test "the longer budget ends with its block and does not reach other threads" do
    DatabaseRetry.outlast_outages do
      assert DatabaseRetry.current_outage
      assert_nil Thread.new { DatabaseRetry.current_outage }.value
      assert DatabaseRetry.outage_tolerant_thread { DatabaseRetry.current_outage }.value
    end
    assert_nil DatabaseRetry.current_outage
  end

  private

  # A host whose waits move the clock the outage budget is measured on.
  def host_on_a_clock
    now = 0.0
    DatabaseRetry.stubs(:monotonic_now).returns(now)
    Host.new.tap do |host|
      host.define_singleton_method(:sleep) do |seconds|
        super(seconds)
        DatabaseRetry.stubs(:monotonic_now).returns(now += seconds)
      end
    end
  end

  def refuse_connection
    raise ActiveRecord::ConnectionNotEstablished, "connection refused"
  end

  # `pg_terminate_backend` signals the backend and returns without waiting for it to
  # die, so a statement issued immediately afterwards can still land on a live
  # session. Wait for the backend to actually be gone, so "the next statement fails"
  # is a fact rather than a race.
  def terminate_backend_of(adapter)
    pid = adapter.select_value("SELECT pg_backend_pid()").to_i

    ActiveRecord::Base.connection_pool.with_connection do |c|
      c.select_value("SELECT pg_terminate_backend(#{pid})")

      50.times do
        break if c.select_value("SELECT count(*) FROM pg_stat_activity WHERE pid = #{pid}").to_i.zero?

        sleep 0.02
      end
    end
  end
end
