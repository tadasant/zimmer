# frozen_string_literal: true

require "test_helper"

# GOOD_JOB_AGENTS_RESERVED_THREADS against GoodJob itself: a real capsule, with its own
# LISTEN/NOTIFY and thread pools, built from the string ConnectionBudget produces, taking
# rows AgentSessionJob's own enqueue helpers wrote. Only the turn is fake: it holds its
# thread until the test lets go.
#
# Polling is off except where a test says so, so a turn that starts was handed over by the
# announcement of its own row and not found by a later sweep.
class AgentsReservedThreadsTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  # What stands in for a turn: it records its session and waits.
  HELD_TURN = ->(session_id, turns) do
    gate = turns[:gates].compute_if_absent(session_id) { Queue.new }
    turns[:started] << session_id
    gate.pop
  end

  PERSON = TurnSource.new(surface: "slack", modality: "text")
  ENV_KEYS = %w[GOOD_JOB_AGENTS_THREADS GOOD_JOB_AGENTS_RESERVED_THREADS].freeze

  setup do
    clear_queue
    @previous_env = ENV.to_h.slice(*ENV_KEYS)
    @turns = turns = { started: Queue.new, gates: Concurrent::Map.new }
    # Replaced and put back rather than prepended to: the class is shared with every other
    # test in the process, and some of them read #perform's own signature.
    @perform = AgentSessionJob.instance_method(:perform)
    AgentSessionJob.define_method(:perform) { |session_id, *, **| HELD_TURN.call(session_id, turns) }
    @adapter = GoodJob::Adapter.new(execution_mode: :external)
    @next_session = 0
  end

  teardown do
    stop_worker
    AgentSessionJob.define_method(:perform, @perform)
    ENV_KEYS.each { |key| ENV.delete(key) }
    @previous_env.each { |key, value| ENV[key] = value }
    clear_queue
  end

  test "with no reservation, machine turns fill every thread and a person's turn waits" do
    start_worker(threads: 3, reserved: 0)
    assert_equal 1, agents_pools.size

    machines = 3.times.map { machine_turn }
    assert_started(*machines)
    person = person_turn
    assert_nothing_starts

    finish(machines.first)
    assert_started(person)
  end

  test "a person's turn starts while machine turns fill the unreserved threads, which take no more of them" do
    start_worker(threads: 3, reserved: 1)
    assert_equal({ "agents" => 2, ConnectionBudget::PERSON_TURN_POOL => 1 }, agents_pools)

    machines = 2.times.map { machine_turn }
    assert_started(*machines)
    waiting = machine_turn
    assert_nothing_starts

    person = person_turn
    assert_started(person)

    # The reserved thread looks for more work when its turn ends, and this one is not for it.
    finish(person)
    assert_nothing_starts

    finish(machines.first)
    assert_started(waiting)
  end

  test "a person's turns use the unreserved threads too, and still wait once every thread is held" do
    start_worker(threads: 3, reserved: 1)

    people = 3.times.map { person_turn }
    assert_started(*people)
    late = person_turn
    assert_nothing_starts

    finish(people.last)
    assert_started(late)
  end

  # A machine turn's announcement wakes the reserved thread for a look that finds nothing.
  # A person's turn announced during that look finds no idle thread, and must not be left
  # for the next poll.
  test "a person's turn announced while the reserved thread is finding nothing still starts at once" do
    start_worker(threads: 2, reserved: 1)
    assert_started(machine_turn)
    looked, finish_looking = hold_next_empty_look

    machine_turn
    Timeout.timeout(10) { looked.pop }
    person = person_turn
    sleep 0.5 # for the announcement to arrive and be turned away
    finish_looking << true

    assert_started(person)
  end

  test "being ahead of machine turns in the queue is not enough for a reserved thread" do
    start_worker(threads: 2, reserved: 1)
    machine = machine_turn
    assert_started(machine)

    # A machine-written queued message handed off, and a reattach to a running process.
    handoff = turn { |id| AgentSessionJob.enqueue_with_prompt(id, TurnSource.agent.annotate("go on"), priority: -10) }
    turn { |id| AgentSessionJob.enqueue_for_monitoring(id, monitor_pid: 1) }
    assert_nothing_starts

    finish(machine)
    assert_started(handoff)
  end

  test "a handed-off message a person wrote can take a reserved thread" do
    start_worker(threads: 2, reserved: 1)
    assert_started(machine_turn)

    assert_started(turn { |id| AgentSessionJob.enqueue_with_prompt(id, PERSON.annotate("and?"), priority: -10) })
  end

  test "turns queued before the reservation is turned on, or off again, all run" do
    unlabelled = machine_turn
    person = person_turn
    # A row the previous build wrote for a person: right priority, no label.
    from_old_build = person_turn
    rows.where("serialized_params->'arguments'->>0 = ?", from_old_build.to_s).update_all(labels: nil)

    start_worker(threads: 2, reserved: 1)
    ran = 3.times.flat_map { started(1).each { |id| finish(id) } }
    assert_equal [ unlabelled, person, from_old_build ].sort, ran.sort
    stop_worker

    queued = [ person_turn, machine_turn ]
    start_worker(threads: 2, reserved: 0)
    assert_started(*queued)
  end

  test "a delayed person's turn starts on a reserved thread when its time comes" do
    start_worker(threads: 2, reserved: 1)
    assert_started(machine_turn)

    assert_started(turn { |id| AgentSessionJob.enqueue_with_prompt(id, PERSON.annotate("later"), delay: 1.second) })
  end

  # The timer a worker sets from the announcement gets one look at the queue. An announced
  # time cut to the millisecond makes that look early, and it finds nothing. The due time
  # here has the most to lose to such a cut.
  test "a delayed turn is announced for the moment its row is due, not before" do
    start_worker(threads: 2, reserved: 1)
    announced = Queue.new
    @capsule.instance_variable_get(:@notifier).recipients << ->(state) { announced << state }

    due = 2.seconds.from_now.change(usec: 123_900)
    id = turn do |session_id|
      AgentSessionJob.set(wait_until: due).perform_later(session_id, PERSON.annotate("later"))
    end

    state = Timeout.timeout(10) { announced.pop }
    assert_equal rows.sole.scheduled_at, Time.zone.parse(state.fetch(:scheduled_at))
    assert_started(id)
  end

  # GoodJob sets no timer for a turn due within 10ms, and looks at once. The slow pool here
  # puts a turn announced 18ms ahead inside those 10ms by the time GoodJob reads the clock.
  # A look's own setup can hide an early start, so this checks when the look was handed over.
  test "a turn announced just before it is due is not looked for early" do
    start_worker(threads: 2, reserved: 1)
    schedulers = @capsule.instance_variable_get(:@multi_scheduler)
    # The first call in a process is slow enough to use up the 18ms by itself.
    schedulers.create_thread({ queue_name: "agents", scheduled_at: Time.current })
    wait_until_idle
    schedulers.schedulers.first.send(:performer).define_singleton_method(:next?) do |*args|
      sleep 0.01
      super(*args)
    end

    due = 0.018.seconds.from_now
    assert schedulers.create_thread({ queue_name: "agents", scheduled_at: due }), "no look was started"
    assert_operator Time.current, :>=, due
  end

  private

  def rows = GoodJob::Job.where(queue_name: "agents")

  def clear_queue
    GoodJob::Execution.delete_all
    GoodJob::Job.delete_all
    GoodJob::Process.delete_all
  end

  def start_worker(threads:, reserved:)
    ENV["GOOD_JOB_AGENTS_THREADS"] = threads.to_s
    ENV["GOOD_JOB_AGENTS_RESERVED_THREADS"] = reserved.to_s
    # The `agents` pools alone, so the test database is not asked for a whole worker.
    queues = ConnectionBudget.good_job_queues.split(";").grep(/\Aagents/).join(";")
    @capsule = GoodJob::Capsule.new(
      configuration: GoodJob::Configuration.new({ queues: queues, poll_interval: -1, enable_cron: false })
    )
    @capsule.start
    notifier = @capsule.instance_variable_get(:@notifier)
    assert notifier.listening?(timeout: 10), "the capsule never started listening"
    wait_until_idle if rows.none?
  end

  # A starting pool looks at the queue once on its own. GoodJob drops an announcement that
  # finds its last idle thread busy with that look, and with polling off nothing picks the
  # row up later.
  def wait_until_idle
    idle_reads = 0
    Timeout.timeout(10) do
      until idle_reads == 4
        schedulers = @capsule.instance_variable_get(:@multi_scheduler).stats[:schedulers]
        idle_reads = schedulers.all? { |pool| pool[:active_threads].zero? } ? idle_reads + 1 : 0
        sleep 0.05
      end
    end
  end

  def stop_worker
    return if @capsule.nil?

    # A turn may be about to ask for its gate, so keep opening them until the pools drain.
    @capsule.shutdown(timeout: nil)
    Timeout.timeout(20) do
      until @capsule.shutdown?
        @turns[:gates].each_value { |gate| gate << true if gate.num_waiting.positive? }
        sleep 0.05
      end
    end
    @capsule = nil
  end

  def agents_pools
    @capsule.instance_variable_get(:@multi_scheduler).stats[:schedulers].to_h { |s| [ s[:queues], s[:max_threads] ] }
  end

  # Stops the reserved pool's next query after it has come back empty.
  def hold_next_empty_look
    pool = @capsule.instance_variable_get(:@multi_scheduler).schedulers
                   .map { |scheduler| scheduler.send(:performer) }
                   .find { |performer| performer.name == ConnectionBudget::PERSON_TURN_POOL }
    looked = Queue.new
    resume = Queue.new
    held = false
    pool.instance_variable_get(:@metrics).define_singleton_method(:increment_empty_executions) do
      super()
      next if held

      held = true
      looked << true
      resume.pop
    end
    [ looked, resume ]
  end

  def machine_turn = turn { |id| AgentSessionJob.enqueue_with_prompt(id, TurnSource.agent.annotate("status?")) }

  def person_turn = turn { |id| AgentSessionJob.enqueue_with_prompt(id, PERSON.annotate("where is my order?")) }

  # Enqueues through AgentSessionJob, onto GoodJob rather than the test adapter.
  def turn
    id = 900_000_000 + (@next_session += 1)
    AgentSessionJob.stub(:queue_adapter, @adapter) { yield id }
    id
  end

  def finish(id)
    @turns[:gates].fetch(id) << true
  end

  def started(count)
    count.times.map { Timeout.timeout(10) { @turns[:started].pop } }
  rescue Timeout::Error
    flunk "expected #{count} turn(s) to start; queued: #{rows.where(performed_at: nil).count}"
  end

  def assert_started(*ids)
    assert_equal ids.sort, started(ids.size).sort
  end

  def assert_nothing_starts
    sleep 1
    assert_empty @turns[:started], "a turn started that should have waited for a thread"
  end
end
