# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class SessionStateMachineTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  # Test state machine initialization
  # Database default is waiting (1) to match AASM initial state
  test "session initializes in waiting state by database default" do
    session = Session.new(git_root: "https://github.com/test/repo.git", agent_runtime: "claude_code", branch: "main")
    session.save!
    assert session.waiting?, "Session should initialize with database default (waiting)"
  end

  test "session can be set to waiting state" do
    session = Session.new(git_root: "https://github.com/test/repo.git", agent_runtime: "claude_code", branch: "main", status: :waiting)
    session.save!
    assert session.waiting?, "Session should be in waiting state when explicitly set"
  end

  # Test start transition
  test "can start session from waiting state" do
    session = sessions(:waiting)
    session.update!(status: :waiting, git_root: "https://github.com/test/repo.git")

    assert session.may_start?, "Session should be able to start"
    session.start!

    assert session.running?, "Session should be running after start"
    assert_equal 1, session.logs.where(content: "[State Machine] Session started").count
  end

  test "cannot start session without git_root" do
    session = Session.new(git_root: "https://github.com/test/repo.git", agent_runtime: "claude_code", branch: "main", status: :waiting)
    session.save!(validate: false)
    session.update_column(:git_root, nil)

    assert_not session.may_start?, "Session should not be able to start without git_root"
    assert_raises(AASM::InvalidTransition) { session.start! }
  end

  # Test pause transition
  test "can pause session from running state" do
    session = sessions(:waiting)
    session.update!(status: :running)

    assert session.may_pause?, "Session should be able to pause"
    session.pause!

    assert session.needs_input?, "Session should be in needs_input state after pause"
    assert_equal 1, session.logs.where("content LIKE ?", "%Session paused%").count
  end

  test "cannot pause session from waiting state" do
    session = sessions(:waiting)
    session.update!(status: :waiting)

    assert_not session.may_pause?, "Session should not be able to pause from waiting"
  end

  # Test resume transition
  test "can resume session from needs_input state" do
    session = sessions(:waiting)
    session.update!(status: :needs_input, session_id: SecureRandom.uuid)
    session.update!(metadata: { "clone_path" => "/tmp/test-clone" })

    # Create the clone directory for the guard
    FileUtils.mkdir_p("/tmp/test-clone")

    assert session.may_resume?, "Session should be able to resume"
    session.resume!

    # `waiting`, not `running`: the resume HANDS the turn over and the session
    # queues for one of the `agents` lane's worker threads. `start` — fired from
    # inside AgentSessionJob#perform — is the only way into `running` (#1040).
    assert session.waiting?, "Session should be queued for a worker after resume"
    assert_equal 1, session.logs.where("content LIKE ?", "%Session resumed%").count

    session.start!

    assert session.running?, "Session should be running once a worker starts the turn"
  ensure
    FileUtils.rm_rf("/tmp/test-clone")
  end

  test "can resume session from failed state" do
    session = sessions(:waiting)
    session.update!(status: :failed, session_id: SecureRandom.uuid)
    session.update!(metadata: { "clone_path" => "/tmp/test-clone-2" })

    # Create the clone directory for the guard
    FileUtils.mkdir_p("/tmp/test-clone-2")

    assert session.may_resume?, "Session should be able to resume from failed"
    session.resume!

    assert session.waiting?, "Session should be queued for a worker after resume from failed"

    session.start!

    assert session.running?, "Session should be running once a worker starts the turn"
  ensure
    FileUtils.rm_rf("/tmp/test-clone-2")
  end

  # `resume` is deliberately unguarded (#107): AgentSessionJob establishes or
  # validates the clone and fails the session with a specific failure_reason when
  # it cannot, so the state machine stays permissive and lets the job try. What
  # bounds `resume` is its source states, asserted below — not a guard.
  test "resume is bounded by its source states, not by a guard" do
    session = sessions(:waiting)

    %i[waiting needs_input failed].each do |state|
      session.update!(status: state)
      assert session.may_resume?, "resume must be available from #{state}"
    end

    %i[running archived].each do |state|
      session.update!(status: state)
      refute session.may_resume?, "resume must NOT be available from #{state}"
    end
  end

  test "can resume session even without session_id" do
    session = sessions(:waiting)
    session.update!(status: :needs_input, session_id: nil)

    # Guard is permissive - actual validation happens in the job
    assert session.may_resume?, "Session should be able to resume (job handles validation)"
  end

  test "can resume session even without existing clone" do
    session = sessions(:waiting)
    session.update!(status: :needs_input, session_id: SecureRandom.uuid)
    session.update!(metadata: { "clone_path" => "/nonexistent/path" })

    # Guard is permissive - actual validation happens in the job
    assert session.may_resume?, "Session should be able to resume (job handles validation)"
  end

  # Test fail transition
  test "can fail session from running state" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.update!(metadata: { "failure_reason" => "test error" })

    assert session.may_fail?, "Session should be able to fail"
    session.fail!

    assert session.failed?, "Session should be failed"
    assert_equal 1, session.logs.where("content LIKE ?", "%Session failed%").count
  end

  test "can fail session from needs_input state" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)

    assert session.may_fail?, "Session should be able to fail from needs_input"
    session.fail!

    assert session.failed?, "Session should be failed"
  end

  test "can fail session from waiting state" do
    # Failing from waiting is valid when a job fails before process is spawned
    session = sessions(:waiting)
    session.update!(status: :waiting)

    assert session.may_fail?, "Session should be able to fail from waiting"
    session.fail!

    assert session.failed?, "Session should be failed"
  end

  # Test archive transition (now moves to trash)
  test "can archive session from waiting state" do
    session = sessions(:waiting)
    session.update!(status: :waiting)

    assert session.may_archive?, "Session should be able to archive from waiting"
    session.archive!

    assert session.archived?, "Session should be archived"
    assert_equal 1, session.logs.where("content LIKE ?", "%Session moved to trash%").count
    assert_not_nil session.trash_after, "trash_after should be set when session is archived"
  end

  # Undo reads this back (Session#status_to_undo_archive_to); only `failed`
  # survives as itself, everything else rests in needs_input.
  { waiting: :needs_input, running: :needs_input, needs_input: :needs_input, failed: :failed }.each do |from, undo_to|
    test "archive from #{from} records it, and Undo returns to #{undo_to}" do
      session = sessions(:needs_input)
      session.update_columns(status: Session.statuses.fetch(from.to_s))

      session.archive!

      assert_equal from.to_s, session.reload.metadata[SessionStateMachine::STATUS_BEFORE_ARCHIVE_KEY]
      assert_equal undo_to, session.status_to_undo_archive_to
    end
  end

  test "archive names the actor the caller recorded" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)

    session.archive_actor = "session #5225 via the MCP API"
    session.archive!

    line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_equal "[State Machine] Session moved to trash by session #5225 via the MCP API", line
  end

  test "archive says so when no caller recorded an actor" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)

    session.archive!

    line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_equal "[State Machine] Session moved to trash by an unrecorded caller", line
  end

  # Archiving ends every path by which a queued message could be delivered, so a
  # message still `pending` afterwards is one nobody will ever send. It used to
  # stay `pending` regardless, which every reader of the queue takes to mean
  # "still on its way" — production session 6073, where a user's second Slack
  # message queued behind their first and the session archived at the end of
  # that same turn.
  test "archive retires the messages still queued for the session" do
    session = sessions(:waiting)
    session.update!(status: :running)
    queued = session.enqueued_messages.create!(content: "add the onion back", position: 1, status: "pending")

    session.archive!

    assert_equal "undelivered", queued.reload.status
    assert_empty session.enqueued_messages.pending
  end

  test "archive names the queued messages it strands on the trash line" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(content: "add the onion back", position: 1, status: "pending")

    session.archive_actor = "session #5225 via the MCP API"
    session.archive!

    line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_includes line, "Session moved to trash by session #5225 via the MCP API"
    assert_includes line, "1 queued message was never delivered and is now marked undelivered"
    assert_includes line, "add the onion back"
  end

  test "archive counts several stranded queued messages" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(content: "first", position: 1, status: "pending")
    session.enqueued_messages.create!(content: "second", position: 2, status: "pending")

    session.archive!

    line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_includes line, "2 queued messages were never delivered and are now marked undelivered"
    assert_includes line, "first"
    assert_includes line, "second"
  end

  test "archive stays quiet when nothing was queued" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)

    session.archive!

    line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_equal "[State Machine] Session moved to trash by an unrecorded caller", line
  end

  test "archive leaves an already-claimed message alone" do
    session = sessions(:waiting)
    session.update!(status: :running)
    claimed = session.enqueued_messages.create!(content: "in flight", position: 1, status: "processing")

    session.archive!

    assert_equal "processing", claimed.reload.status,
      "a message a worker has already claimed is being delivered, not stranded"
  end

  test "archive pages when it strands a queue" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(content: "add the onion back", position: 1, status: "pending")

    ErrorReporter.expects(:report_message).with do |message, options|
      message == "Queued messages stranded by an archive" &&
        options[:level] == :error &&
        options[:context][:details].include?("add the onion back") &&
        options[:context][:session_id] == session.id
    end

    session.archive!
  end

  # Production session 6377: the PR poller queued the merged-PR notice while the
  # session was mid-turn, the session woke, decided its work was done and
  # archived — refused once by Sessions::ArchiveGuard, then forced after reading
  # the notice in the refusal. Everything there behaved correctly, and Zimmer
  # paged a human at 04:05 UTC about discarding a message it had written to
  # itself telling it to do exactly what it did.
  test "archive does not page when the only thing it strands is the PR-merged notice" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(
      content: AutomatedPrompts.pr_merged_message("https://github.com/tadasant/zimmer/pull/560"),
      position: 1,
      status: "pending",
      origin: "automated_pr_merged"
    )

    ErrorReporter.expects(:report_message).never

    session.archive_forced = true
    session.archive!
  end

  # 2026-08-29, sessions 5933/6422/6447/6920/8357/8441/9438: a spot-queue cleanup
  # Tadas had asked for read each session's queue, forced past the guard as the
  # refusal instructs, and Zimmer paged seven times in three seconds — spawning
  # seven router sessions over an archive it had itself authorized. The messages
  # were stale recovery nudges and a router's own backstop wake, so the origin
  # vocabulary could not tell them apart from a message somebody was waiting on.
  # `force` can: the caller was shown them and accepted the loss.
  test "a forced archive does not page over a caller's message" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(content: "Backstop wake. Re-poll child #10493", position: 1, status: "pending")

    ErrorReporter.expects(:report_message).never

    session.archive_forced = true
    session.archive!
  end

  # Not paging is not the same as not recording. The page is replaced by a
  # queryable line, because "what has been force-discarded, and by whom?" is a
  # fleet-wide question that no single session's timeline answers.
  test "a forced archive records the strand on the log plane instead" do
    session = sessions(:waiting)
    session.update!(status: :running)
    message = session.enqueued_messages.create!(content: "stale nudge", position: 1, status: "pending")
    ErrorReporter.stubs(:report_message)

    entries = capture_log_entries do
      session.archive_actor = "session #10502 via the MCP API (bulk)"
      session.archive_forced = true
      session.archive!
    end

    severity, line = entries.find { |_severity, content| content.include?("[StrandedQueue]") }
    assert line, "a forced strand leaves a ledger entry"
    assert_equal "WARN", severity,
      "an authorized discard is not a fault, and ERROR would page through the log-error alert instead"
    assert_includes line, "session=#{session.id}"
    assert_includes line, "forced=true"
    assert_includes line, "session #10502 via the MCP API (bulk)"
    assert_includes line, "##{message.id}(caller)"
  end

  # The unforced path is the failure the alert was built for and stays loud
  # whatever the message was. HealthMonitorService's sweep, the harvest job and
  # the fork cleanup all archive without consulting Sessions::ArchiveGuard, so
  # nobody has read anything — which is exactly how the mis-credited-PR bug
  # behind #555 surfaced, on a status-summary fork the harvest job archived.
  test "archive still pages when a system sweep strands a PR-merged notice unread" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(
      content: AutomatedPrompts.pr_merged_message("https://github.com/tadasant/zimmer/pull/560"),
      position: 1,
      status: "pending",
      origin: "automated_pr_merged"
    )

    ErrorReporter.expects(:report_message).with do |message, options|
      message == "Queued messages stranded by an archive" && options[:context][:details].include?("has been merged")
    end

    session.archive_actor = "Zimmer's stale-session sweep (untouched for 7 days)"
    session.archive!
  end

  # Not paging is not the same as not recording. The row still retires and the
  # archive line still names it, so the discard stays readable afterwards.
  test "archive still retires and names a stranded PR-merged notice" do
    session = sessions(:waiting)
    session.update!(status: :running)
    notice = session.enqueued_messages.create!(
      content: AutomatedPrompts.pr_merged_message("https://github.com/tadasant/zimmer/pull/560"),
      position: 1,
      status: "pending",
      origin: "automated_pr_merged"
    )
    ErrorReporter.stubs(:report_message)

    session.archive_forced = true
    session.archive!

    assert_equal "undelivered", notice.reload.status
    line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_includes line, "1 queued message was never delivered and is now marked undelivered"
    assert_includes line, "pull/560", "the preview is truncated, but it still identifies the notice"
  end

  # The exemption is about one message's meaning, not about automation. A merge
  # conflict left unresolved is still true after the archive, and nothing else
  # says it — so it keeps paging.
  test "archive still pages when it strands a merge-conflict notice" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(
      content: AutomatedPrompts.merge_conflict_message("https://github.com/tadasant/zimmer/pull/560"),
      position: 1,
      status: "pending",
      origin: "automated_merge_conflict"
    )

    ErrorReporter.expects(:report_message).with do |message, options|
      message == "Queued messages stranded by an archive" &&
        options[:context][:details].include?("merge conflicts on your PR")
    end

    session.archive!
  end

  # A mixed queue is one archive, and `force` covers all of it: the refusal lists
  # every pending row, so the caller read both before it forced.
  test "a forced archive records a mixed queue in one entry and pages for none of it" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(
      content: AutomatedPrompts.pr_merged_message("https://github.com/tadasant/zimmer/pull/560"),
      position: 1,
      status: "pending",
      origin: "automated_pr_merged"
    )
    session.enqueued_messages.create!(content: "add the onion back", position: 2, status: "pending")

    ErrorReporter.expects(:report_message).never

    entries = capture_log_entries do
      session.archive_forced = true
      session.archive!
    end

    line = entries.map(&:last).find { |content| content.include?("[StrandedQueue]") }
    assert_includes line, "retired=2"
    assert_includes line, "(automated_pr_merged)"
    assert_includes line, "(caller)"

    archive_line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_includes archive_line, "2 queued messages were never delivered",
      "the archive line still records both"
  end

  # The same mixed queue on an unforced path is the case the exemption used to
  # narrow. Nobody read either message, so both are on the page.
  test "an unforced archive pages for every message in a mixed queue" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(
      content: AutomatedPrompts.pr_merged_message("https://github.com/tadasant/zimmer/pull/560"),
      position: 1,
      status: "pending",
      origin: "automated_pr_merged"
    )
    session.enqueued_messages.create!(content: "add the onion back", position: 2, status: "pending")

    ErrorReporter.expects(:report_message).with do |message, options|
      message == "Queued messages stranded by an archive" &&
        options[:context][:details].include?("add the onion back") &&
        options[:context][:details].include?("has been merged") &&
        options[:context][:details].include?("2 message(s) still queued")
    end

    session.archive_actor = "Zimmer's stale-session sweep (untouched for 7 days)"
    session.archive!
  end

  # Production session 8810, 2026-08-31T17:14:34Z. A machine-created
  # status-summary fork of #7340 failed to boot ("Runtime session id ... is
  # already in use"), and the cleanup that owns those forks archived it — an
  # UNFORCED path, because the fork cleanup never consults Sessions::ArchiveGuard.
  # The one thing in its queue was the recovery nudge Zimmer's own spot-hold sweep
  # had written to it. No human message existed anywhere in that hierarchy, and
  # the page still fired and burned a router session.
  test "an unforced archive does not page when the only thing it strands is a recovery nudge" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(
      content: AutomatedPrompts.system_recovery(
        reason: "Zimmer's spot-hold sweep found this session's re-check had stopped firing"
      ),
      position: 1,
      status: "pending",
      origin: "automated_recovery_nudge"
    )

    ErrorReporter.expects(:report_message).never

    session.archive_actor = "the status-summary fork cleanup"
    session.archive!
  end

  # Not paging is not the same as not recording. "Nothing was lost" is a claim,
  # and the ledger line is what makes it auditable — `forced=false` is what tells
  # this branch from the authorized-discard one in a grep.
  test "an unforced archive over only recovery nudges records the strand instead" do
    session = sessions(:waiting)
    session.update!(status: :running)
    nudge = session.enqueued_messages.create!(
      content: AutomatedPrompts.system_recovery(reason: "a deploy restarted this session"),
      position: 1,
      status: "pending",
      origin: "automated_recovery_nudge"
    )
    ErrorReporter.stubs(:report_message)

    entries = capture_log_entries do
      session.archive_actor = "the status-summary fork cleanup"
      session.archive!
    end

    severity, line = entries.find { |_severity, content| content.include?("[StrandedQueue]") }
    assert line, "a self-addressed strand leaves a ledger entry"
    assert_equal "WARN", severity,
      "nothing was lost, and ERROR would page through the log-error alert instead"
    assert_includes line, "session=#{session.id}"
    assert_includes line, "forced=false"
    assert_includes line, "the status-summary fork cleanup"
    assert_includes line, "##{nudge.id}(automated_recovery_nudge)"
    assert_equal "undelivered", nudge.reload.status, "the row is still retired"
  end

  # The subtraction is from the alert's payload only. The archive line is the
  # per-session record of what the archive cost and must keep naming every row,
  # whether or not anybody was waiting on it.
  test "the archive line still names a stranded recovery nudge that did not page" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(
      content: AutomatedPrompts.system_recovery(reason: "a deploy restarted this session"),
      position: 1,
      status: "pending",
      origin: "automated_recovery_nudge"
    )
    ErrorReporter.expects(:report_message).never

    session.archive!

    line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_includes line, "1 queued message was never delivered and is now marked undelivered"
    assert_includes line, "AUTOMATED SYSTEM MESSAGE"
  end

  # The guard against over-suppression, and the reason this is a partition rather
  # than a blanket skip: one nudge sharing a queue with a real message must not
  # buy that message silence. The page counts only what somebody is waiting on,
  # and says how many nudges it left out so the page and the archive line cannot
  # disagree about how many rows retired.
  test "an unforced archive pages for the caller's message and names the nudge it left out" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(
      content: AutomatedPrompts.system_recovery(reason: "a deploy restarted this session"),
      position: 1,
      status: "pending",
      origin: "automated_recovery_nudge"
    )
    session.enqueued_messages.create!(content: "add the onion back", position: 2, status: "pending")

    ErrorReporter.expects(:report_message).with do |message, options|
      message == "Queued messages stranded by an archive" &&
        options[:context][:details].include?("add the onion back") &&
        options[:context][:details].exclude?("AUTOMATED SYSTEM MESSAGE") &&
        options[:context][:details].include?("1 message(s) still queued") &&
        options[:context][:details].include?("1 automated recovery nudge")
    end

    session.archive_actor = "Zimmer's stale-session sweep (untouched for 7 days)"
    session.archive!

    archive_line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_includes archive_line, "2 queued messages were never delivered",
      "the archive line still records both"
  end

  # A nudge dropped from a MIXED queue is discarded-without-paging just as much as
  # one dropped from a queue of its own, so the fleet-wide grep has to see both.
  # The alert body's footnote is per session and does not answer that question.
  test "an unforced archive ledgers the nudge it suppressed even when it also pages" do
    session = sessions(:waiting)
    session.update!(status: :running)
    nudge = session.enqueued_messages.create!(
      content: AutomatedPrompts.system_recovery(reason: "a deploy restarted this session"),
      position: 1,
      status: "pending",
      origin: "automated_recovery_nudge"
    )
    session.enqueued_messages.create!(content: "add the onion back", position: 2, status: "pending")
    ErrorReporter.stubs(:report_message)

    entries = capture_log_entries do
      session.archive_actor = "Zimmer's stale-session sweep (untouched for 7 days)"
      session.archive!
    end

    severity, line = entries.find { |_severity, content| content.include?("[StrandedQueue]") }
    assert line, "the suppressed nudge is still on the log plane"
    assert_equal "WARN", severity
    assert_includes line, "forced=false"
    assert_includes line, "retired=1", "the ledger names the suppressed row, not the paged one"
    assert_includes line, "##{nudge.id}(automated_recovery_nudge)"
  end

  # Deliberately an application-level failure rather than a StatementInvalid: a
  # real SQL error inside the transition's own transaction poisons the connection,
  # so the log insert that follows would fail too and the archive would roll back.
  # Stubbing one would assert a resilience the code does not have.
  test "archive completes even if retiring the queue blows up" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(content: "add the onion back", position: 1, status: "pending")
    Session.any_instance.stubs(:alert_on_stranded_enqueued_messages).raises(RuntimeError, "boom")

    session.archive!

    assert session.reload.archived?, "a failed side effect must not block the transition"
    line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_equal "[State Machine] Session moved to trash by an unrecorded caller", line,
      "the clause is dropped rather than half-written when the side effect fails"
  end

  # The clause describes what the write actually moved, not what was selected —
  # so a queue holding a claimed row alongside pending ones names only the
  # pending ones, and counts them correctly.
  test "archive names only the retired rows when the queue is mixed" do
    session = sessions(:waiting)
    session.update!(status: :running)
    claimed = session.enqueued_messages.create!(content: "already claimed", position: 1, status: "processing")
    session.enqueued_messages.create!(content: "genuinely stranded", position: 2, status: "pending")

    session.archive!

    line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_includes line, "1 queued message was never delivered"
    assert_includes line, "genuinely stranded"
    assert_not_includes line, "already claimed"
    assert_equal "processing", claimed.reload.status
  end

  # The `needs_input` half of the same invariant. AgentSessionJob drains the
  # queue before it pauses, so this only fires for what that ordering cannot
  # reach: a message enqueued between its read and this transition committing,
  # and every pause that originates somewhere other than a turn ending — the MCP
  # `pause` action, the REST pause endpoint, the web pause button,
  # Sessions::InterruptService, SessionRecoveryService.
  test "pause hands a still-queued message to the drain job" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(content: "and now the other half", position: 1, status: "pending")

    assert_enqueued_with(job: EnqueuedMessageDrainJob, args: [ session.id ]) do
      session.pause!
    end
  end

  test "pause with an empty queue schedules no drain" do
    session = sessions(:waiting)
    session.update!(status: :running)

    assert_no_enqueued_jobs(only: EnqueuedMessageDrainJob) { session.pause! }
  end

  # A claimed row is already on its way to the agent; scheduling a drain for it
  # would be a guaranteed no-op.
  test "pause schedules no drain for an already-claimed message" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(content: "in flight", position: 1, status: "processing")

    assert_no_enqueued_jobs(only: EnqueuedMessageDrainJob) { session.pause! }
  end

  # A session that pauses straight into a scheduled sleep is still at rest with a
  # message queued for it, and `waiting` is a resting state the queue is owed
  # delivery in (#566). The premise this test used to pin — "it has a wake armed,
  # and that wake's turn drains the queue" — was not true: the wake fires with its
  # own prompt and the queue stays behind it. The drain is scheduled either way;
  # EnqueuedMessageDrainJob decides under its own re-read whether this particular
  # `waiting` session can take the message.
  test "pause that goes straight to sleep still schedules a drain" do
    session = sessions(:waiting)
    session.update!(status: :running, metadata: { "pending_sleep" => true })
    session.enqueued_messages.create!(content: "later", position: 1, status: "pending")

    assert_enqueued_with(job: EnqueuedMessageDrainJob, args: [ session.id ]) { session.pause! }
    assert session.reload.waiting?
  end

  test "a broken drain scheduler cannot wedge the pause" do
    session = sessions(:waiting)
    session.update!(status: :running)
    session.enqueued_messages.create!(content: "and now the other half", position: 1, status: "pending")
    EnqueuedMessageDrainJob.stubs(:set).raises(StandardError, "good_job is on fire")
    ErrorReporter.stubs(:report_exception)

    session.pause!

    assert session.reload.needs_input?, "a failed side effect must not block the transition"
  end

  # The archive line reports these; Github::PrPollPass reads the same
  # answer to decide a session is waiting on a specific event rather than merely
  # idle, so the "never polled" and "bad shape" cases matter to both (#494).
  test "unresolved_pr_urls counts open and never-polled PRs and drops terminal ones" do
    session = sessions(:waiting)
    session.update!(custom_metadata: {
      "github_pull_request_urls" => %w[
        https://github.com/o/r/pull/1
        https://github.com/o/r/pull/2
        https://github.com/o/r/pull/3
        https://github.com/o/r/pull/4
      ],
      "github_pull_request_statuses" => {
        "https://github.com/o/r/pull/1" => "open",
        "https://github.com/o/r/pull/3" => "merged",
        "https://github.com/o/r/pull/4" => "closed"
      }
    })

    assert_equal %w[https://github.com/o/r/pull/1 https://github.com/o/r/pull/2],
      session.unresolved_pr_urls
  end

  test "unresolved_pr_urls is empty when nothing is tracked or the shape is wrong" do
    session = sessions(:waiting)
    assert_empty session.unresolved_pr_urls

    # update_column, not update!: the session card partial assumes this key is an
    # array, so broadcasting the card on a deliberately-malformed value raises in
    # the view rather than in the method under test.
    session.update_column(:custom_metadata, { "github_pull_request_urls" => "not-an-array" })
    assert_empty session.reload.unresolved_pr_urls
  end

  test "archive names pull requests it is leaving unresolved" do
    session = sessions(:waiting)
    session.update!(
      status: :needs_input,
      custom_metadata: {
        "github_pull_request_urls" => [ "https://github.com/o/r/pull/152" ],
        "github_pull_request_statuses" => { "https://github.com/o/r/pull/152" => "open" }
      }
    )

    session.archive_actor = "session #5225 via the MCP API"
    session.archive!

    line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_includes line, "Session moved to trash by session #5225 via the MCP API"
    assert_includes line, "1 tracked pull request had not reached a terminal state"
    assert_includes line, "no merge notification will be delivered for it"
    assert_includes line, "https://github.com/o/r/pull/152"
  end

  test "archive counts several unresolved pull requests, including ones never polled" do
    session = sessions(:waiting)
    session.update!(
      status: :needs_input,
      custom_metadata: {
        "github_pull_request_urls" => [ "https://github.com/o/r/pull/1", "https://github.com/o/r/pull/2" ],
        "github_pull_request_statuses" => { "https://github.com/o/r/pull/1" => "open" }
      }
    )

    session.archive!

    line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_includes line, "2 tracked pull requests had not reached a terminal state"
    assert_includes line, "no merge notification will be delivered for them"
    assert_includes line, "https://github.com/o/r/pull/1, https://github.com/o/r/pull/2"
  end

  test "archive stays quiet about pull requests that already reached a terminal state" do
    session = sessions(:waiting)
    session.update!(
      status: :needs_input,
      custom_metadata: {
        "github_pull_request_urls" => [ "https://github.com/o/r/pull/1", "https://github.com/o/r/pull/2" ],
        "github_pull_request_statuses" => {
          "https://github.com/o/r/pull/1" => "merged",
          "https://github.com/o/r/pull/2" => "closed"
        }
      }
    )

    session.archive!

    line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_equal "[State Machine] Session moved to trash by an unrecorded caller", line
  end

  test "archive tolerates a statuses value that is not a hash" do
    session = sessions(:waiting)
    session.update!(
      status: :needs_input,
      custom_metadata: {
        "github_pull_request_urls" => [ "https://github.com/o/r/pull/1" ],
        "github_pull_request_statuses" => "not-a-hash"
      }
    )

    session.archive!

    assert session.reload.archived?, "a bad metadata shape must not take the transition down"
    line = session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_includes line, "https://github.com/o/r/pull/1"
  end

  test "archive falls back to the plain line rather than letting the description break the transition" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)
    session.stubs(:unresolved_pr_clause).raises(StandardError, "unreadable")

    session.archive!

    assert session.reload.archived?, "describing the archive must not be able to take the transition down"
    assert_equal "[State Machine] Session moved to trash",
                 session.logs.where("content LIKE ?", "%Session moved to trash%").sole.content
    assert_not_nil session.trash_after, "the trash bookkeeping after the log line must still run"
  end

  test "archive does not reuse an actor across a later archive of the same instance" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)

    session.archive_actor = "a user in the web UI"
    session.archive!
    assert_nil session.archive_actor, "the actor is consumed by the line it feeds"

    session.unarchive_to_needs_input!
    session.archive!

    lines = session.logs.where("content LIKE ?", "%Session moved to trash%").order(:id).pluck(:content)
    assert_equal [ "[State Machine] Session moved to trash by a user in the web UI",
                   "[State Machine] Session moved to trash by an unrecorded caller" ], lines
  end

  test "archive sets archived_at timestamp" do
    session = sessions(:waiting)
    session.update!(status: :needs_input, archived_at: nil)

    assert_nil session.archived_at
    session.archive!

    session.reload
    assert_not_nil session.archived_at, "archived_at should be set by archive state transition"
    assert_in_delta Time.current, session.archived_at, 2.seconds
  end

  test "can archive session from needs_input state" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)

    assert session.may_archive?, "Session should be able to archive from needs_input"
    session.archive!

    assert session.archived?, "Session should be archived"
  end

  test "can archive session from failed state" do
    session = sessions(:waiting)
    session.update!(status: :failed)

    assert session.may_archive?, "Session should be able to archive from failed"
    session.archive!

    assert session.archived?, "Session should be archived"
  end

  # Can archive from running state (user force-archiving stuck session)
  test "can archive session from running state" do
    session = sessions(:waiting)
    session.update!(status: :running)

    # Archiving from running is allowed (force-archive stuck sessions)
    assert session.may_archive?, "Session should be able to archive from running"
    session.archive!

    assert session.archived?, "Session should be archived"
  end

  # Test unarchive transitions (restore from trash)
  test "can unarchive to waiting" do
    session = sessions(:waiting)
    session.update!(status: :archived, trash_after: 7.days.from_now)

    assert session.may_unarchive_to_waiting?, "Session should be able to unarchive to waiting"
    session.unarchive_to_waiting!

    assert session.waiting?, "Session should be waiting after unarchive"
    assert_equal 1, session.logs.where("content LIKE ?", "%restored from trash to waiting%").count
    assert_nil session.trash_after, "trash_after should be cleared when restoring from trash"
  end

  test "can unarchive to failed" do
    session = sessions(:waiting)
    session.update!(status: :archived, trash_after: 7.days.from_now)

    assert session.may_unarchive_to_failed?, "Session should be able to unarchive to failed"
    session.unarchive_to_failed!

    assert session.failed?, "Session should be failed after unarchive"
    assert_equal 1, session.logs.where("content LIKE ?", "%restored from trash to failed%").count
    assert_nil session.trash_after, "trash_after should be cleared when restoring from trash"
  end

  test "can unarchive to needs_input" do
    session = sessions(:waiting)
    session.update!(status: :archived, trash_after: 7.days.from_now)

    assert session.may_unarchive_to_needs_input?, "Session should be able to unarchive to needs_input"
    session.unarchive_to_needs_input!

    assert session.needs_input?, "Session should be needs_input after unarchive"
    assert_equal 1, session.logs.where("content LIKE ?", "%restored from trash to needs_input%").count
    assert_nil session.trash_after, "trash_after should be cleared when restoring from trash"
  end

  # Test elapsed time reset
  test "start resets last_timeline_entry_at to current time" do
    session = sessions(:waiting)
    old_time = 1.hour.ago
    session.update!(status: :waiting, git_root: "https://github.com/test/repo.git", last_timeline_entry_at: old_time)

    freeze_time do
      session.start!
      session.reload

      assert_equal Time.current, session.last_timeline_entry_at, "last_timeline_entry_at should be reset to current time on start"
    end
  end

  test "resume resets last_timeline_entry_at to current time" do
    session = sessions(:waiting)
    old_time = 30.minutes.ago
    session.update!(status: :needs_input, session_id: SecureRandom.uuid, last_timeline_entry_at: old_time)
    session.update!(metadata: { "clone_path" => "/tmp/test-clone" })

    FileUtils.mkdir_p("/tmp/test-clone")

    freeze_time do
      session.resume!
      session.reload

      assert_equal Time.current, session.last_timeline_entry_at, "last_timeline_entry_at should be reset to current time on resume"
    end
  ensure
    FileUtils.rm_rf("/tmp/test-clone")
  end

  test "resume from failed state resets last_timeline_entry_at" do
    session = sessions(:waiting)
    old_time = 2.hours.ago
    session.update!(status: :failed, session_id: SecureRandom.uuid, last_timeline_entry_at: old_time)
    session.update!(metadata: { "clone_path" => "/tmp/test-clone-failed" })

    FileUtils.mkdir_p("/tmp/test-clone-failed")

    freeze_time do
      session.resume!
      session.reload

      assert_equal Time.current, session.last_timeline_entry_at, "last_timeline_entry_at should be reset on resume from failed"
    end
  ensure
    FileUtils.rm_rf("/tmp/test-clone-failed")
  end

  test "resume from waiting state resets last_timeline_entry_at" do
    session = sessions(:waiting)
    old_time = 1.hour.ago
    session.update!(status: :waiting, git_root: "https://github.com/test/repo.git", last_timeline_entry_at: old_time)

    freeze_time do
      session.resume!
      session.reload

      assert_equal Time.current, session.last_timeline_entry_at, "last_timeline_entry_at should be reset on resume from waiting"
    end
  end

  # Test MCP failure metadata clearing on resume
  test "resume clears stale MCP failure metadata from custom_metadata" do
    session = sessions(:waiting)
    session.update!(
      status: :failed,
      custom_metadata: {
        "should_fail_session" => true,
        "mcp_connection_checked" => true,
        "mcp_failed_servers" => [ { "name" => "test-server", "status" => "failed" } ],
        "mcp_failure_reason" => "MCP server(s) failed to connect: test-server",
        "mcp_servers_status" => { "test-server" => { "status" => "failed" } },
        "other_key" => "should_be_preserved"
      }
    )

    session.resume!
    session.reload

    # MCP failure keys should be cleared
    assert_nil session.custom_metadata["should_fail_session"], "should_fail_session should be cleared"
    assert_nil session.custom_metadata["mcp_connection_checked"], "mcp_connection_checked should be cleared"
    assert_nil session.custom_metadata["mcp_failed_servers"], "mcp_failed_servers should be cleared"
    assert_nil session.custom_metadata["mcp_failure_reason"], "mcp_failure_reason should be cleared"

    # mcp_servers_status is reset, not dropped: the previous run's `failed` verdict
    # goes, but the servers stay listed so the key never reads as "no servers
    # configured" (#465). The fixture configures context7; test-server is carried
    # over from the hash, since the reset spans the union of the two.
    assert_equal(
      { "context7" => { "status" => "pending" }, "test-server" => { "status" => "pending" } },
      session.custom_metadata["mcp_servers_status"],
      "mcp_servers_status should be floored to pending, not deleted")

    # Other keys should be preserved
    assert_equal "should_be_preserved", session.custom_metadata["other_key"], "other_key should be preserved"
  end

  # zimmer#465: resume used to DELETE mcp_servers_status outright. That is what
  # made the key absent on sessions that plainly had MCP servers — every resume
  # wiped it, and it only came back once the next run got far enough for
  # TranscriptPollerService to reach McpStatusPersisting. Until then a
  # get_session/REST reader saw no key at all, which is indistinguishable from
  # "no servers configured".
  test "resume leaves a pending entry for every configured server instead of dropping the key" do
    session = sessions(:waiting)
    session.update!(
      status: :needs_input,
      custom_metadata: {
        "mcp_servers_status" => {
          "context7" => { "status" => "connected", "connected_at" => "2026-09-04T10:00:00Z" }
        }
      }
    )

    session.resume!
    session.reload

    statuses = session.custom_metadata["mcp_servers_status"]
    assert_not_nil statuses, "mcp_servers_status must survive a resume"
    assert_equal [ "context7" ], statuses.keys
    assert_equal "pending", statuses.dig("context7", "status"),
      "the previous run's connected verdict must not be carried into the new one"
    assert_nil statuses.dig("context7", "connected_at"),
      "the previous run's connected_at must not survive either"
  end

  test "resume floors auto-injected servers too, not just user-selected ones" do
    session = sessions(:needs_input) # mcp_servers: []
    session.update!(custom_metadata: { "injected_mcp_servers" => [ "zimmer-self-session" ] })

    session.resume!
    session.reload

    assert_equal({ "zimmer-self-session" => { "status" => "pending" } },
      session.custom_metadata["mcp_servers_status"])
    assert_equal [ "zimmer-self-session" ], session.custom_metadata["injected_mcp_servers"],
      "unrelated custom_metadata keys must be preserved"
  end

  test "resume drops mcp_servers_status entirely when there is nothing to list" do
    session = sessions(:needs_input) # mcp_servers: [], nothing injected
    session.update!(custom_metadata: { "mcp_servers_status" => {}, "should_fail_session" => true })

    session.resume!
    session.reload

    assert_nil session.custom_metadata["mcp_servers_status"],
      "a session with no servers and no history has no floor to stand on, so the key goes"
  end

  # `all_mcp_servers` reaches the AIR catalog through `plugin_mcp_servers`, and
  # PluginsConfig returns [] when the catalog cannot be resolved. Resetting over
  # `all_mcp_servers` alone would let that blip delete the key on the very path
  # this fix exists to protect, so the reset spans the names already in the hash
  # too.
  test "resume keeps the key when the server list resolves empty under a catalog failure" do
    session = sessions(:needs_input)
    session.update!(
      custom_metadata: { "mcp_servers_status" => { "context7" => { "status" => "connected" } } }
    )
    Session.any_instance.stubs(:all_mcp_servers).returns([])

    session.resume!
    session.reload

    assert_equal({ "context7" => { "status" => "pending" } },
      session.custom_metadata["mcp_servers_status"],
      "a soft-failing catalog read must not be able to delete the status surface")
  end

  # A plugin-bundled server is neither in the mcp_servers column nor in
  # injected_mcp_servers; it reaches all_mcp_servers through plugin_mcp_servers.
  test "resume floors plugin-bundled servers" do
    session = sessions(:needs_input)
    Session.any_instance.stubs(:plugin_mcp_servers).returns([ "plugin-bundled-server" ])

    session.resume!
    session.reload

    assert_equal({ "plugin-bundled-server" => { "status" => "pending" } },
      session.custom_metadata["mcp_servers_status"])
  end

  # The thrash guard: an unchanged floor must not re-issue the write. Without it,
  # every resume of every session would touch custom_metadata and re-broadcast the
  # session card for no change at all.
  test "resume issues no custom_metadata UPDATE when the floor is already what is stored" do
    session = sessions(:waiting)
    session.update!(
      status: :needs_input,
      custom_metadata: { "mcp_servers_status" => { "context7" => { "status" => "pending" } } }
    )

    writes = 0
    # Anchored to the statement's verb: a SELECT that lists its columns (as Rails
    # 8.1.4.1 does) names "updated_at" before "custom_metadata", and a bare /UPDATE/i
    # would count every reload as a write.
    counter = ->(*, payload) { writes += 1 if payload[:sql].to_s.match?(/\A\s*UPDATE\b.*custom_metadata/m) }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
      session.resume!
    end
    session.reload

    assert_equal 0, writes, "an unchanged floor must not re-issue the custom_metadata UPDATE"
    assert_equal({ "context7" => { "status" => "pending" } }, session.custom_metadata["mcp_servers_status"])
  end

  # An empty custom_metadata is exactly the absent-key state #465 is about, so the
  # floor has to be written here too rather than skipped for want of a hash to
  # edit. The fixture configures context7.
  test "resume floors an empty custom_metadata rather than leaving the key absent" do
    session = sessions(:waiting)
    session.update!(status: :failed, custom_metadata: {})

    session.resume!
    session.reload

    assert session.waiting?, "the resume queues the turn; a worker's `start` makes it running"
    assert_equal({ "mcp_servers_status" => { "context7" => { "status" => "pending" } } },
      session.custom_metadata)
  end

  test "resume does not fail when custom_metadata is nil" do
    session = sessions(:waiting)
    session.update!(status: :failed)
    session.update_column(:custom_metadata, nil)

    # Should not raise an error
    session.resume!
    session.reload

    assert session.waiting?, "the resume queues the turn; a worker's `start` makes it running"
    assert_equal({ "context7" => { "status" => "pending" } },
      session.custom_metadata["mcp_servers_status"],
      "a nil custom_metadata is still floored, not left absent")
  end

  test "resume clears MCP metadata when resuming from needs_input state" do
    session = sessions(:waiting)
    session.update!(
      status: :needs_input,
      custom_metadata: {
        "should_fail_session" => true,
        "mcp_connection_checked" => true
      }
    )

    session.resume!
    session.reload

    assert_nil session.custom_metadata["should_fail_session"]
    assert_nil session.custom_metadata["mcp_connection_checked"]
  end

  test "resume only clears MCP keys that exist" do
    session = sessions(:waiting)
    session.update!(
      status: :failed,
      custom_metadata: {
        "should_fail_session" => true,
        "other_data" => "preserved"
      }
    )

    session.resume!
    session.reload

    assert_nil session.custom_metadata["should_fail_session"]
    assert_equal "preserved", session.custom_metadata["other_data"]
    # Should not have empty string keys or nil values from clearing non-existent keys
    assert_not session.custom_metadata.key?("mcp_failed_servers")
  end

  # Test callbacks
  test "start callback clears running_job_id" do
    session = sessions(:waiting)
    session.update!(status: :waiting, running_job_id: "test-job-id", git_root: "https://github.com/test/repo.git")

    # The start event's pause callback will clear running_job_id
    # Actually, start doesn't have a cleanup_running_job callback, only pause/fail/corrupt/archive do
    # Let's test pause callback instead
    session.update!(status: :running, running_job_id: "test-job-id")
    session.pause!

    session.reload
    assert_nil session.running_job_id, "running_job_id should be cleared after pause"
  end

  test "archive callback sets trash expiry and enqueues deferred cleanup" do
    session = sessions(:waiting)
    session.update!(status: :needs_input, archived_at: Time.current)
    clone_path = "/tmp/test-clone-archive-#{SecureRandom.hex(4)}"
    FileUtils.mkdir_p(clone_path)
    session.update!(metadata: { "clone_path" => clone_path })

    assert File.directory?(clone_path), "Clone directory should exist"

    # Archive SHOULD enqueue a deferred cleanup job
    assert_enqueued_with(job: DeferredCloneCleanupJob) do
      session.archive!
    end

    # Clone should still exist after archive (preserved until deferred cleanup runs)
    assert File.directory?(clone_path), "Clone directory should still exist after archive"

    # trash_after should be set as safety net
    session.reload
    assert_not_nil session.trash_after, "trash_after should be set after archive"
    assert_in_delta 4.days.from_now, session.trash_after, 60, "trash_after should be ~4 days from now"
  ensure
    FileUtils.rm_rf(clone_path) if clone_path && File.directory?(clone_path)
  end

  # Test invalid transitions
  test "raises error on invalid transition" do
    session = sessions(:waiting)
    session.update!(status: :waiting)

    # Cannot pause from waiting (only running sessions can be paused)
    assert_raises(AASM::InvalidTransition) { session.pause! }
  end

  # Test state predicates
  test "state predicates work correctly" do
    session = sessions(:waiting)

    session.update!(status: :waiting)
    assert session.waiting?
    assert_not session.running?
    assert_not session.needs_input?
    assert_not session.failed?
    assert_not session.archived?

    session.update!(status: :running)
    assert_not session.waiting?
    assert session.running?

    session.update!(status: :needs_input)
    assert session.needs_input?

    session.update!(status: :failed)
    assert session.failed?

    session.update!(status: :archived)
    assert session.archived?
  end

  # Test full lifecycle
  test "full session lifecycle" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code",
      branch: "main",
      session_id: SecureRandom.uuid,
      status: :waiting  # Explicitly set to waiting to test the full lifecycle
    )

    assert session.waiting?, "New session should be waiting"

    # Start session
    session.start!
    assert session.running?, "Session should be running after start"

    # Pause session
    session.pause!
    assert session.needs_input?, "Session should be needs_input after pause"

    # Resume session
    clone_path = "/tmp/test-clone-lifecycle-#{SecureRandom.hex(4)}"
    FileUtils.mkdir_p(clone_path)
    session.update!(metadata: { "clone_path" => clone_path }, archived_at: Time.current)

    session.resume!
    assert session.waiting?, "Session should be queued for a worker after resume"

    session.start!
    assert session.running?, "Session should be running once a worker starts the turn"

    # Pause again
    session.pause!
    assert session.needs_input?, "Session should be needs_input again"

    # Archive session
    session.archive!
    assert session.archived?, "Session should be archived"

    # Clone should still exist after archive (preserved for trash retention)
    assert File.directory?(clone_path), "Clone should still exist after archive"

    # trash_after should be set for eventual cleanup by EmptyTrashJob
    session.reload
    assert_not_nil session.trash_after, "trash_after should be set after archive"
  ensure
    FileUtils.rm_rf(clone_path) if clone_path && File.directory?(clone_path)
  end

  # Test that AASM state transitions trigger broadcasts via after_update_commit
  test "pause! triggers broadcasts to update Turbo Stream clients" do
    session = sessions(:waiting)
    session.update!(status: :running)

    broadcasts_called = []

    # Mock the broadcast methods to track calls without actually broadcasting
    %i[broadcast_status_badge broadcast_follow_up_form broadcast_running_loader broadcast_header_actions].each do |method|
      session.define_singleton_method(method) do
        broadcasts_called << method
      end
    end

    session.pause!

    # Five calls, not four: `broadcast_header_actions` fires twice. Once for the
    # transition, and once more because the pause callback bumps
    # `custom_metadata["needs_input_count"]`, and every custom_metadata write
    # re-renders that partial. The counter goes through merge_custom_metadata!,
    # which re-dispatches the broadcasts a raw UPDATE would have skipped.
    assert_equal 5, broadcasts_called.length, "All 4 broadcast methods should be called"
    assert_equal 2, broadcasts_called.count(:broadcast_header_actions)
    assert_includes broadcasts_called, :broadcast_status_badge
    assert_includes broadcasts_called, :broadcast_follow_up_form
    assert_includes broadcasts_called, :broadcast_running_loader
  end

  test "start! triggers broadcasts to update Turbo Stream clients" do
    session = sessions(:waiting)
    session.update!(status: :waiting, git_root: "https://github.com/test/repo.git")

    broadcasts_called = []

    %i[broadcast_status_badge broadcast_follow_up_form broadcast_running_loader broadcast_header_actions].each do |method|
      session.define_singleton_method(method) do
        broadcasts_called << method
      end
    end

    session.start!

    assert_equal 4, broadcasts_called.length, "All 4 broadcast methods should be called"
  end

  test "fail! triggers broadcasts to update Turbo Stream clients" do
    session = sessions(:waiting)
    session.update!(status: :running)

    broadcasts_called = []

    %i[broadcast_status_badge broadcast_follow_up_form broadcast_running_loader broadcast_header_actions].each do |method|
      session.define_singleton_method(method) do
        broadcasts_called << method
      end
    end

    session.fail!

    assert_equal 4, broadcasts_called.length, "All 4 broadcast methods should be called"
  end

  test "resume! triggers broadcasts to update Turbo Stream clients" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)

    broadcasts_called = []

    %i[broadcast_status_badge broadcast_follow_up_form broadcast_running_loader broadcast_header_actions].each do |method|
      session.define_singleton_method(method) do
        broadcasts_called << method
      end
    end

    session.resume!

    # Five calls, not four: resume! also changes custom_metadata, and that
    # callback re-broadcasts the header actions. That second cable write has
    # always been sent — it became visible to this stub only once
    # #broadcast_custom_metadata_change stopped duplicating the body of
    # #broadcast_header_actions and started calling it (#524). Pinned exactly, so
    # a future change to either count fails here rather than passing quietly.
    assert_equal(
      { broadcast_status_badge: 1, broadcast_follow_up_form: 1, broadcast_running_loader: 1, broadcast_header_actions: 2 },
      broadcasts_called.tally
    )
  end

  test "archive! triggers broadcasts to update Turbo Stream clients" do
    session = sessions(:waiting)
    session.update!(status: :needs_input, archived_at: nil)
    # Prevent actual clone cleanup by setting a non-existent path
    session.metadata["clone_path"] = "/nonexistent/path"
    session.save!

    broadcasts_called = []

    %i[broadcast_status_badge broadcast_follow_up_form broadcast_running_loader broadcast_header_actions].each do |method|
      session.define_singleton_method(method) do
        broadcasts_called << method
      end
    end

    session.archive!

    assert_equal 4, broadcasts_called.length, "All 4 broadcast methods should be called"
  end

  # Test notification staleness marking
  test "resume marks session notifications as stale" do
    session = sessions(:waiting)
    session.update!(status: :needs_input, session_id: SecureRandom.uuid)

    # Create active notifications for this session
    notification1 = Notification.create!(session: session, notification_type: "needs_input", stale: false)
    notification2 = Notification.create!(session: session, notification_type: "session_failed", stale: false)

    # Create a notification for a different session (should not be affected)
    other_session = sessions(:running)
    other_notification = Notification.create!(session: other_session, notification_type: "needs_input", stale: false)

    session.resume!

    notification1.reload
    notification2.reload
    other_notification.reload

    assert notification1.stale?, "Notification should be marked stale when session is resumed"
    assert notification2.stale?, "All notifications for the session should be marked stale"
    assert_not other_notification.stale?, "Notifications for other sessions should not be affected"
  end

  test "archive destroys all notifications for the session" do
    session = sessions(:waiting)
    session.update!(status: :needs_input, session_id: SecureRandom.uuid, archived_at: nil)
    session.metadata["clone_path"] = "/nonexistent/path"
    session.save!

    # Create active notifications for this session
    Notification.create!(session: session, notification_type: "needs_input", stale: false)
    Notification.create!(session: session, notification_type: "session_complete", stale: false)

    # Create a notification for a different session (should not be affected)
    other_session = sessions(:running)
    other_notification = Notification.create!(session: other_session, notification_type: "needs_input", stale: false)

    session.archive!

    assert_equal 0, session.notifications.count, "All notifications for the archived session should be destroyed"
    assert Notification.exists?(other_notification.id), "Notifications for other sessions should not be affected"
  end

  test "resume does not fail if marking notifications stale raises an error" do
    session = sessions(:waiting)
    session.update!(status: :needs_input, session_id: SecureRandom.uuid)

    # Mock Notification to raise an error
    Notification.stub(:mark_session_stale, ->(_) { raise StandardError, "Database error" }) do
      # Should not raise - errors are logged but don't block state transition
      assert_nothing_raised do
        session.resume!
      end
    end

    assert session.waiting?, "Session should still transition out of needs_input despite notification error"
  end

  test "archive does not fail if dismissing notifications raises an error" do
    session = sessions(:waiting)
    session.update!(status: :needs_input, session_id: SecureRandom.uuid, archived_at: nil)
    session.metadata["clone_path"] = "/nonexistent/path"
    session.save!

    # Create a notification so destroy_all has something to process
    Notification.create!(session: session, notification_type: "needs_input", stale: false)

    # Stub notifications to return an object whose destroy_all raises
    raising_relation = Object.new
    raising_relation.define_singleton_method(:destroy_all) { raise StandardError, "Database error" }

    session.stub(:notifications, raising_relation) do
      # Should not raise - errors are logged but don't block state transition
      assert_nothing_raised do
        session.archive!
      end
    end

    assert session.archived?, "Session should still transition to archived despite notification error"
  end

  # Test sleep transition
  test "can sleep session from needs_input state" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)

    assert session.may_sleep?, "Session should be able to sleep from needs_input"
    session.sleep!

    assert session.waiting?, "Session should be waiting after sleep"
    assert_equal 1, session.logs.where("content LIKE ?", "%Session sleeping%").count
  end

  test "cannot sleep session from running state" do
    session = sessions(:waiting)
    session.update!(status: :running)

    assert_not session.may_sleep?, "Session should not be able to sleep from running"
    assert_raises(AASM::InvalidTransition) { session.sleep! }
  end

  test "cannot sleep session from waiting state" do
    session = sessions(:waiting)
    session.update!(status: :waiting)

    assert_not session.may_sleep?, "Session should not be able to sleep from waiting"
  end

  test "cannot sleep session from failed state" do
    session = sessions(:waiting)
    session.update!(status: :failed)

    assert_not session.may_sleep?, "Session should not be able to sleep from failed"
  end

  test "cannot sleep session from archived state" do
    session = sessions(:waiting)
    session.update!(status: :archived)

    assert_not session.may_sleep?, "Session should not be able to sleep from archived"
  end

  test "sleep then resume lifecycle" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code",
      branch: "main",
      session_id: SecureRandom.uuid,
      status: :waiting
    )

    session.start!
    assert session.running?

    session.pause!
    assert session.needs_input?

    session.sleep!
    assert session.waiting?, "Session should be waiting after sleep"

    session.resume!
    assert session.waiting?, "the resume queues the turn for a worker"

    session.start!
    assert session.running?, "Session should be running once a worker starts the turn"
  end

  # === Tests for warn_if_pr_goal_captured_no_url (pause/fail/archive callback) ===

  # A session for the backstop tests: PR-flavored goal, nothing recorded, and —
  # unless a test says otherwise — a runtime that has been spawned at least once.
  # That last part is not decoration. The warning is carved out for a session
  # that never got an agent turn (#356), and `runtime_started` is what
  # `AgentSessionJob` stamps the instant it records a spawned pid, so a session
  # standing in for one that ran has to carry it. `start!` alone does not: in
  # production the metadata write comes first, immediately before the transition.
  def pr_goal_session(custom_metadata: {}, ran: true)
    Session.create!(
      git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code",
      branch: "main",
      session_id: SecureRandom.uuid,
      status: :waiting,
      goal: "Open a PR, confirm CI is green, and stop.",
      custom_metadata: custom_metadata,
      metadata: ran ? { "runtime_started" => true } : {}
    )
  end

  def missing_pr_url_warnings(session)
    session.logs.where(level: "warning").select do |log|
      log.content.include?(TranscriptHooks::GithubPrUrlHook::MISSING_PR_URL_WARNING_MARKER)
    end
  end

  test "pause warns when a session with a pull-request goal recorded no PR URL" do
    session = pr_goal_session
    session.start!

    session.pause!

    warning = session.logs.where(level: "warning").find { |log| log.content.include?(TranscriptHooks::GithubPrUrlHook::MISSING_PR_URL_WARNING_MARKER) }
    assert_not_nil warning, "expected pause to warn about the missing PR URL"
  end

  test "pause does not warn when the session recorded a PR URL" do
    session = pr_goal_session(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/test/repo/pull/1" ] })
    session.start!

    session.pause!

    assert_empty session.logs.where(level: "warning").select { |log| log.content.include?(TranscriptHooks::GithubPrUrlHook::MISSING_PR_URL_WARNING_MARKER) }
  end

  # `fail` and `archive` are where the miss becomes permanent: a paused session
  # gets another turn to open its PR, a failed or archived one does not (#313).

  test "fail warns when a session with a pull-request goal recorded no PR URL" do
    session = pr_goal_session
    session.start!

    session.fail!

    assert_equal 1, missing_pr_url_warnings(session).size, "expected fail to warn about the missing PR URL"
  end

  test "archive warns when a session with a pull-request goal recorded no PR URL" do
    session = pr_goal_session
    session.start!
    session.pause!
    session.logs.destroy_all # isolate archive from the pause that preceded it

    session.archive!

    assert_equal 1, missing_pr_url_warnings(session).size, "expected archive to warn about the missing PR URL"
  end

  test "fail does not warn when the session recorded a PR URL" do
    session = pr_goal_session(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/test/repo/pull/1" ] })
    session.start!

    session.fail!

    assert_empty missing_pr_url_warnings(session)
  end

  test "archive does not warn when the session recorded a PR URL" do
    session = pr_goal_session(custom_metadata: { "github_pull_request_urls" => [ "https://github.com/test/repo/pull/1" ] })
    session.start!

    session.archive!

    assert_empty missing_pr_url_warnings(session)
  end

  # A session that never ran a turn never had the chance to open a PR, so there
  # is nothing for the backstop to have caught. Both `fail` and `archive`
  # transition directly from `waiting`, which is how such a session reaches the
  # call site at all (#356).

  test "archive straight from waiting does not warn about a session that never ran" do
    session = pr_goal_session(ran: false)

    session.archive!

    assert_empty missing_pr_url_warnings(session),
                 "a session trashed before it started never had a turn in which to open a PR"
  end

  test "fail straight from waiting does not warn about a session that never ran" do
    session = pr_goal_session(ran: false)

    session.fail!

    assert_empty missing_pr_url_warnings(session)
  end

  # The other direction, and the one #313 is about. Suppressing more than
  # never-ran sessions turns the backstop back into the silent failure it exists
  # to end, so the ran-but-recorded-nothing case has to keep firing on both
  # terminal transitions.

  test "archive still warns about a session that ran and recorded no PR URL" do
    session = pr_goal_session
    session.start!
    session.pause!
    session.logs.destroy_all # isolate archive from the pause that preceded it

    session.archive!

    assert_equal 1, missing_pr_url_warnings(session).size
  end

  test "fail still warns about a session that ran and recorded no PR URL" do
    session = pr_goal_session
    session.start!

    session.fail!

    assert_equal 1, missing_pr_url_warnings(session).size
  end

  # A session that never recorded `runtime_started` but whose transcript the
  # poller did fill has had an agent speak into it, whatever the metadata says.
  test "archive still warns about a never-started session that nonetheless has a transcript" do
    session = pr_goal_session(ran: false)
    session.update!(transcript: { type: "assistant", message: { role: "assistant", content: "hi" } }.to_json)

    session.archive!

    assert_equal 1, missing_pr_url_warnings(session).size
  end

  # The dedup guard is on the warning log itself, so all three call sites share
  # one budget of one warning per session — which is what makes adding call
  # sites free of timeline spam.
  test "a session that pauses, warns, and then archives warns exactly once" do
    session = pr_goal_session
    session.start!

    session.pause!
    assert_equal 1, missing_pr_url_warnings(session).size, "expected the pause to warn"

    session.archive!

    assert_equal 1, missing_pr_url_warnings(session).size, "archive must not repeat the warning pause already wrote"
  end

  test "a session that pauses, warns, and then fails warns exactly once" do
    session = pr_goal_session
    session.start!

    session.pause!
    session.fail!

    assert_equal 1, missing_pr_url_warnings(session).size, "fail must not repeat the warning pause already wrote"
  end

  # The commonest real terminal sequence: a session dies, and the user trashes
  # it afterwards. Both new call sites fire, and between them they must still
  # produce one warning.
  test "a session that fails, warns, and is then archived warns exactly once" do
    session = pr_goal_session
    session.start!

    session.fail!
    assert_equal 1, missing_pr_url_warnings(session).size, "expected the failure to warn"

    session.archive!

    assert_equal 1, missing_pr_url_warnings(session).size, "archive must not repeat the warning fail already wrote"
  end

  # One budget of one warning per session only buys one shot, so the pause that
  # spends it has to be a pause the session actually came to rest in. A recovery
  # pause is not: Zimmer's own process was interrupted and a sweep is about to
  # continue the session. It is also the pause that fires no wake and sends no
  # push, so the warning it wrote was one nobody was ever shown (#558).

  test "a recovery pause does not spend the missing-PR-URL warning" do
    session = pr_goal_session
    session.start!
    session.update!(metadata: session.metadata.to_h.merge("paused_by" => "recovery"))

    session.pause!

    assert_empty missing_pr_url_warnings(session),
      "a pause Zimmer caused is not a rest state and must not spend the session's one warning"
    assert session.reload.needs_input?, "only the warning is deferred — the transition still happens"
  end

  # The shape this came from: session 5679 started at 13:05:44Z, took a deploy
  # interrupt at 13:11:19Z, warned at 13:11:20Z, resumed at 13:11:24Z, then ran
  # for two more days, opened a PR through a route the hook did not recognise,
  # and came to rest at 03:01:06Z the next day with nothing recorded and nothing
  # said. The warning belongs at the end of that, where the miss is true — not at
  # minute six, where every session with a PR goal looks identical.
  test "a session interrupted early still warns at the rest state it reaches later" do
    session = pr_goal_session
    session.start!

    # 13:11:19Z — worker shutdown during a deploy. AgentSessionJob's
    # InterruptError handler writes the marker, then pauses the session.
    session.update!(metadata: session.metadata.to_h.merge("paused_by" => "recovery"))
    session.pause!
    assert_empty missing_pr_url_warnings(session), "the interrupt pause must say nothing"

    # 13:11:24Z — the auto-continue. `resume` clears the marker and queues the turn.
    session.resume!
    assert_not session.recovery_pause?, "resume clears the recovery marker"
    session.start!

    # Two days later: the turn ends, the session hands back to its human, and
    # still nothing is recorded.
    session.pause!

    warnings = missing_pr_url_warnings(session)
    assert_equal 1, warnings.size,
      "the pause the session actually came to rest in is the one that must warn"
    resumed = session.logs.where("content LIKE ?", "%Session resumed%").last
    assert_operator warnings.first.id, :>, resumed.id,
      "and it must be written at that pause, not carried over from the interrupt"
  end

  # The other half of the same bet: deferring must not turn into repeating. The
  # dedup guard is untouched, so however many interrupts a session takes, the
  # first real hand-back warns and no later one does.
  test "a session that takes several interrupts and then rests warns exactly once" do
    session = pr_goal_session
    session.start!

    3.times do
      session.update!(metadata: session.metadata.to_h.merge("paused_by" => "recovery"))
      session.pause!
      session.resume!
      session.start!
    end

    session.pause!
    session.resume!
    session.start!
    session.pause!

    assert_equal 1, missing_pr_url_warnings(session).size,
      "the budget is still one warning per session — deferring it must not multiply it"
  end

  # The promise the deferral rests on expiring, driven through the real sweep
  # rather than by calling the make-good directly: with no session_id every
  # continue attempt fails validation, and the pass that spends
  # MAX_CONTINUE_ATTEMPTS drops the marker and abandons the session. Nothing
  # sweeps it after that, so this is where the deferred warning comes due.
  test "the deferred warning is written when the recovery promise expires" do
    session = pr_goal_session
    session.start!
    session.update!(metadata: session.metadata.to_h.merge("paused_by" => "recovery"))
    session.pause!
    session.update!(running_job_id: nil, session_id: nil)
    assert_empty missing_pr_url_warnings(session)

    (SessionContinuation::MAX_CONTINUE_ATTEMPTS - 1).times { CleanupOrphanedSessionsJob.perform_now }
    assert_empty missing_pr_url_warnings(session),
      "a recovery-paused session with budget left is still on its way back to running"

    CleanupOrphanedSessionsJob.perform_now

    assert_equal 1, missing_pr_url_warnings(session).size,
      "giving up on the recovery is what turns that pause into a rest state"
  end

  # And it must not be gated on the session resting in `needs_input`, the way the
  # give-up *announcement* is. A recovery pause carrying `pending_sleep` is
  # bounced straight on to `waiting` by execute_pending_sleep with nothing armed
  # to resume it (CleanupOrphanedSessionsJob calls that "a permanently stranded
  # dead state"), so it is the session most in need of the warning and the one a
  # resting-state guard would skip.
  test "the deferred warning is written for a session the interrupt bounced to waiting" do
    session = pr_goal_session
    session.start!
    session.update!(metadata: session.metadata.to_h.merge("paused_by" => "recovery", "pending_sleep" => true))

    session.pause!

    assert session.reload.waiting?, "execute_pending_sleep bounces this pause straight on to waiting"
    session.update!(running_job_id: nil, session_id: nil)

    SessionContinuation::MAX_CONTINUE_ATTEMPTS.times { CleanupOrphanedSessionsJob.perform_now }

    assert_equal 1, missing_pr_url_warnings(session).size,
      "a stranded session must not lose the warning its interrupt pause deferred"
  end

  test "abandoning a recovery pause completes when the missing-PR-URL check raises" do
    session = pr_goal_session
    session.start!
    session.update!(metadata: session.metadata.to_h.merge("paused_by" => "recovery"))
    session.pause!
    session.update!(running_job_id: nil, session_id: nil)
    before = session.needs_input_transition_count

    TranscriptHooks::GithubPrUrlHook.stub(:warn_if_pr_goal_captured_no_url, ->(*) { raise "boom" }) do
      assert_nothing_raised do
        SessionContinuation::MAX_CONTINUE_ATTEMPTS.times { CleanupOrphanedSessionsJob.perform_now }
      end
    end

    assert_equal before + 1, session.reload.needs_input_transition_count,
      "the deferred announcement is the load-bearing half and must survive a broken warning"
  end

  # A warning that breaks a state transition is worse than the thing it warns
  # about — and on these two events the transition is running cleanup.
  test "archive completes its cleanup when the missing-PR-URL check raises" do
    session = pr_goal_session
    session.start!

    TranscriptHooks::GithubPrUrlHook.stub(:warn_if_pr_goal_captured_no_url, ->(*) { raise "boom" }) do
      assert_nothing_raised { session.archive! }
    end

    assert session.archived?, "archive must still complete"
    # set_trash_expiry is the callback immediately before the new call, so it is
    # the one that proves the raise did not truncate the rest of the block.
    assert_not_nil session.reload.trash_after, "archive bookkeeping must not be skipped"
  end

  test "fail completes when the missing-PR-URL check raises" do
    session = pr_goal_session
    session.start!

    TranscriptHooks::GithubPrUrlHook.stub(:warn_if_pr_goal_captured_no_url, ->(*) { raise "boom" }) do
      assert_nothing_raised { session.fail! }
    end

    assert session.failed?, "fail must still complete"
  end

  # A status-summary fork is Zimmer's own bookkeeping throwaway and is disposed
  # of by archiving, so it must not warn. The goal check alone does not cover
  # it: ForkSessionService copies the source's goal, and
  # SessionStatusSummaryGenerator only strips it in #prepare_fork — which
  # #abandon_fork runs *before* on the "source went to the trash mid-copy" path.
  # So the fork under test keeps its inherited PR-flavored goal, which is the
  # state the explicit carve-out in the hook exists for.
  test "archiving an abandoned status-summary fork does not warn about a missing PR URL" do
    source = pr_goal_session
    fork = pr_goal_session
    fork.update!(metadata: fork.metadata.to_h.merge(SessionStatusSummaryGenerator::FORK_MARKER => source.id))
    fork.start!

    assert fork.status_summary_fork?, "the fixture must actually be a fork"
    assert fork.goal.present?, "this test is only meaningful while the fork still carries a PR goal"

    fork.archive!

    assert_empty missing_pr_url_warnings(fork)
  end

  # === Tests for execute_pending_sleep (pause callback) ===

  test "pause executes pending sleep when pending_sleep flag is set" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code",
      branch: "main",
      session_id: SecureRandom.uuid,
      status: :waiting
    )

    session.start!
    assert session.running?

    session.update!(metadata: (session.metadata || {}).merge("pending_sleep" => true))

    session.pause!
    assert session.waiting?, "Session should be waiting after pause with pending_sleep"
    assert_nil session.reload.metadata["pending_sleep"], "pending_sleep flag should be cleared"
    assert session.logs.where("content LIKE ?", "%Session sleeping%").exists?
  end

  test "pause does not sleep when pending_sleep flag is absent" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code",
      branch: "main",
      session_id: SecureRandom.uuid,
      status: :waiting
    )

    session.start!
    session.pause!

    assert session.needs_input?, "Session should remain in needs_input without pending_sleep"
  end

  test "pending sleep lifecycle: running with flag → pause → waiting → resume → running" do
    session = Session.create!(
      git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code",
      branch: "main",
      session_id: SecureRandom.uuid,
      status: :waiting
    )

    session.start!
    assert session.running?

    session.update!(metadata: (session.metadata || {}).merge("pending_sleep" => true))
    session.pause!
    assert session.waiting?, "Session should be waiting after deferred sleep"

    session.resume!
    assert session.waiting?, "the resume queues the turn for a worker"

    session.start!
    assert session.running?, "Session should be running once a worker starts the turn"
  end

  # === Tests for enqueue_session_inference_if_needed (pause callback) ===
  # SessionTitleJob does both titling and category inference, so the pause
  # callback enqueues it when title work OR category work is still pending.

  test "pause enqueues SessionTitleJob when session has auto_generated_title flag" do
    session = sessions(:waiting)
    session.update!(status: :running, metadata: { "auto_generated_title" => true })

    assert_enqueued_with(job: SessionTitleJob, args: [ session.id ]) do
      session.pause!
    end
  end

  # A session sleeping and waking on a short self-wake pauses once per wake,
  # and without this check every pause with the title or category still pending
  # enqueues a fresh SessionTitleJob behind the one already waiting — 100 of
  # them were ready on 2026-09-02 for ~45 such sessions. The queued one reads
  # the transcript when it runs, so the second is pure queue load.
  test "pause does not enqueue a second SessionTitleJob while one is still queued for the session" do
    session = sessions(:waiting)
    session.update!(status: :running, metadata: { "auto_generated_title" => true })
    GoodJob::Job.create!(
      job_class: "SessionTitleJob", queue_name: "inference", scheduled_at: 1.minute.from_now,
      serialized_params: { "job_class" => "SessionTitleJob", "arguments" => [ session.id ] }
    )

    assert_no_enqueued_jobs(only: SessionTitleJob) do
      session.pause!
    end
  end

  # `fail` runs the same two enqueue helpers as `pause`, so a failed session
  # whose title job is already waiting is coalesced the same way.
  test "fail does not enqueue a second SessionTitleJob while one is still queued for the session" do
    session = sessions(:waiting)
    session.update!(status: :running, metadata: { "auto_generated_title" => true })
    GoodJob::Job.create!(
      job_class: "SessionTitleJob", queue_name: "inference", scheduled_at: 1.minute.from_now,
      serialized_params: { "job_class" => "SessionTitleJob", "arguments" => [ session.id ] }
    )

    assert_no_enqueued_jobs(only: SessionTitleJob) do
      session.fail!
    end
  end

  test "pause enqueues SessionTitleJob again once the earlier one has finished" do
    session = sessions(:waiting)
    session.update!(status: :running, metadata: { "auto_generated_title" => true })
    GoodJob::Job.create!(
      job_class: "SessionTitleJob", queue_name: "inference", scheduled_at: 1.minute.ago,
      finished_at: 30.seconds.ago,
      serialized_params: { "job_class" => "SessionTitleJob", "arguments" => [ session.id ] }
    )

    assert_enqueued_with(job: SessionTitleJob, args: [ session.id ]) do
      session.pause!
    end
  end

  test "pause does not enqueue SessionTitleJob when title was manually set" do
    session = sessions(:waiting)
    session.update!(status: :running, metadata: { "some_key" => "value" })

    assert_no_enqueued_jobs(only: SessionTitleJob) do
      session.pause!
    end
  end

  test "pause does not enqueue SessionTitleJob when auto_generated_title is false" do
    session = sessions(:waiting)
    session.update!(status: :running, metadata: { "auto_generated_title" => false })

    assert_no_enqueued_jobs(only: SessionTitleJob) do
      session.pause!
    end
  end

  # === Tests for push notifications on pause (opt-in) and fail (always) ===

  test "pause enqueues debounced SendPushNotificationJob when push_notifications_enabled is true" do
    session = sessions(:waiting)
    session.update!(status: :running, push_notifications_enabled: true)

    assert_enqueued_jobs 1, only: SendPushNotificationJob do
      session.pause!
    end

    enqueued = ActiveJob::Base.queue_adapter.enqueued_jobs.find { |j| j["job_class"] == "SendPushNotificationJob" }
    assert_not_nil enqueued, "Expected a SendPushNotificationJob to be enqueued"

    # Job is scheduled with a wait (debounced), not enqueued immediately
    assert enqueued["scheduled_at"].present?, "needs_input push notification should be scheduled with a wait"

    # Args: [session_id, :needs_input (serialized), custom_message=nil, transition_marker=<count>]
    args = enqueued["arguments"]
    assert_equal session.id, args[0]
    # Symbols are serialized via ActiveJob::Serializers::SymbolSerializer in queue payload
    assert_equal "needs_input", args[1].is_a?(Hash) ? args[1]["value"] : args[1]
    assert_nil args[2]
    assert_equal session.reload.custom_metadata["needs_input_count"], args[3]
  end

  test "pause does not enqueue SendPushNotificationJob when push_notifications_enabled is false" do
    session = sessions(:waiting)
    session.update!(status: :running, push_notifications_enabled: false)

    assert_no_enqueued_jobs(only: SendPushNotificationJob) do
      session.pause!
    end
  end

  test "pause increments needs_input_count on each transition" do
    session = sessions(:waiting)
    session.update!(status: :running, push_notifications_enabled: true)

    session.pause!
    first_count = session.reload.custom_metadata["needs_input_count"]
    assert_equal 1, first_count

    session.update!(status: :running)
    session.pause!
    second_count = session.reload.custom_metadata["needs_input_count"]
    assert_equal 2, second_count
  end

  test "fail enqueues SendPushNotificationJob when push_notifications_enabled is true" do
    session = sessions(:waiting)
    session.update!(status: :running, push_notifications_enabled: true)

    assert_enqueued_with(job: SendPushNotificationJob, args: [ session.id, :session_failed ]) do
      session.fail!
    end
  end

  test "fail enqueues SendPushNotificationJob even when push_notifications_enabled is false" do
    # Terminal failures bypass the per-session opt-in: by the time fail! fires,
    # retries are exhausted and the user would otherwise see a silent status flip.
    # This is the core fix for silent MCP-connection-failure sessions.
    session = sessions(:waiting)
    session.update!(status: :running, push_notifications_enabled: false)

    assert_enqueued_with(job: SendPushNotificationJob, args: [ session.id, :session_failed ]) do
      session.fail!
    end
  end

  test "fail from any prior state enqueues SendPushNotificationJob" do
    # The fail event allows from waiting/running/needs_input. Any fail transition
    # is a terminal event the user wants to know about, regardless of opt-in.
    session = sessions(:waiting)
    session.update!(status: :waiting, push_notifications_enabled: false)

    assert_enqueued_with(job: SendPushNotificationJob, args: [ session.id, :session_failed ]) do
      session.fail!
    end
  end

  # === cancel_pending_one_time_wake_triggers ===

  test "resume cancels pending one-time schedule conditions targeting this session" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)

    trigger = Trigger.create!(
      name: "Per-session wake",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Wake",
      reuse_session: true,
      last_session_id: session.id,
      trigger_conditions_attributes: [
        { condition_type: "schedule", configuration: { "scheduled_at" => 1.hour.from_now.iso8601, "timezone" => "UTC" } }
      ]
    )
    condition = trigger.trigger_conditions.first
    assert_nil condition.last_triggered_at

    session.reload
    session.resume!

    condition.reload
    assert_not_nil condition.last_triggered_at, "One-time schedule condition should be marked fired after resume"
  end

  # === follow-up resume preserves pending wake-ups (#898) ===

  test "a follow-up resume leaves pending one-time wake-ups armed" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)
    child = sessions(:running)
    conditions = wake_set_for(session, watched: [ child ])

    session.reload.resume_for_follow_up!

    conditions.each do |condition|
      assert_nil condition.reload.last_triggered_at,
        "a follow-up adds to the session's wait; it must not consume wake condition #{condition.id}"
    end
  end

  # #1212. A session that answers a follow-up while still holding the wall-clock
  # wake it armed for itself goes back to sleep on it. Router 19239 did not: it
  # answered at 04:18:38Z with a 04:32:00Z backstop armed and sat in the homepage
  # action queue for the whole fourteen minutes, with two children still running
  # and nothing whatsoever for a human to do.
  test "a follow-up resume puts the session back to sleep on the wake it kept" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)
    child = sessions(:running)
    conditions = wake_set_for(session, watched: [ child ])

    session.reload.resume_for_follow_up!
    assert_equal true, session.reload.metadata["pending_sleep"]
    assert_equal Sessions::StopRecord::FOLLOW_UP_RESLEEP,
      session.metadata[Sessions::StopRecord::PENDING_SLEEP_REASON]

    # The resume queues the turn; a worker picks it up and the turn then ends.
    session.start!
    session.pause!

    assert session.reload.waiting?,
      "a session still holding its own armed backstop is on a wait, not in the action queue"
    conditions.each { |condition| assert_nil condition.reload.last_triggered_at }
    assert session.awaiting_scheduled_wake?,
      "and the wake it kept is what collects it from waiting"
  end

  # The reported sequence end to end, in the order 19239 ran it: arm a backstop
  # mid-turn, sleep on it, take a human follow-up, answer, come to rest. The
  # session must not touch the action queue at either rest.
  test "answering a follow-up mid-sleep returns the session to the wait it was already on" do
    session = sessions(:waiting)
    session.update!(status: :running)
    conditions = wake_set_for(session, watched: [], scheduled_at: 30.minutes.from_now.iso8601)
    session.merge_metadata!(
      Sessions::StopRecord.pending_sleep(Sessions::StopRecord::SCHEDULED_WAKE)
    )

    session.reload.pause!
    assert session.reload.waiting?, "the turn that armed the backstop slept on it"

    # The human's answer arrives and the session takes a turn for it.
    session.resume_for_follow_up!
    session.start!
    session.pause!

    assert session.reload.waiting?,
      "answering the human did not end the wait, so the session must not rest in needs_input"
    assert_nil conditions.sole.reload.last_triggered_at,
      "and the backstop that will collect it is still armed"
  end

  # The anti-over-correction guard, and the reason the re-sleep asks for a
  # SCHEDULE rather than any armed wake. A set of session watchers can be left
  # holding nothing if the sessions they watch never transition through a watched
  # event again; resting in needs_input keeps such a session visible instead of
  # trading that for an indefinite sleep (#648).
  test "a follow-up resume rests in needs_input when only session watchers are armed" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)
    child = sessions(:running)
    conditions = wake_set_for(session, watched: [ child ], scheduled_at: nil)

    session.reload.resume_for_follow_up!
    assert_not session.reload.metadata["pending_sleep"],
      "no scheduled backstop means no guaranteed wake, so the session must not be put back to sleep"

    session.start!
    session.pause!

    assert session.reload.needs_input?
    conditions.each { |condition| assert_nil condition.reload.last_triggered_at }
  end

  # The other guard, #1172's: the intent carries PENDING_SLEEP_REQUIRES_WAKE, so a
  # backstop that fires or is retired during the answered turn voids it and the
  # session comes to rest where the operator can see it.
  test "a follow-up re-sleep is dropped when its backstop fires during the turn" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)
    child = sessions(:running)
    conditions = wake_set_for(session, watched: [ child ])

    session.reload.resume_for_follow_up!
    assert_equal true, session.reload.metadata["pending_sleep"]

    session.start!
    conditions.each { |condition| condition.update!(last_triggered_at: Time.current) }
    session.pause!

    assert session.reload.needs_input?,
      "sleeping with nothing left armed strands the session where only StrandedSleepRescue looks"
    assert_not session.metadata["pending_sleep"], "and the void intent is cleared, not left to surprise a later turn"
  end

  # Preserving is for wakes that can still fire. One that cannot would otherwise
  # survive as an `enabled`, unfired row that reads as armed on /triggers and is
  # collected by nothing.
  test "a follow-up resume consumes a watcher whose watched session can never transition again" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)
    child = sessions(:running)
    child.update!(status: :archived, archived_at: 1.hour.ago)
    conditions = wake_set_for(session, watched: [ child ], scheduled_at: nil)

    session.reload.resume_for_follow_up!

    conditions.each do |condition|
      assert_not_nil condition.reload.last_triggered_at,
        "a watcher that can no longer fire is a dead row, not a preserved wake"
    end
  end

  test "the follow-up resume flag does not leak into a later deliberate resume" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)
    child = sessions(:running)
    conditions = wake_set_for(session, watched: [ child ])

    session.reload.resume_for_follow_up!
    assert_not session.follow_up_resume, "the flag is cleared in an ensure"

    session.start!
    session.pause!
    session.reload.resume!

    conditions.each do |condition|
      assert_not_nil condition.reload.last_triggered_at,
        "the next resume is an ordinary takeover and must consume as before"
    end
  end

  # === system-recovery resume preserves pending wake-ups ===
  #
  # An interruption nudge is Zimmer restarting the session's own process, not
  # anyone deciding it should wake. Consuming its wake-ups there is what stranded
  # orchestrator #4388 in needs_input for ~22 hours with five children it was
  # supposed to be watching and a deadline backstop that could no longer fire.

  # Build the wake set an orchestrator actually registers: watchers on children
  # plus a wake_me_up_later deadline backstop.
  def wake_set_for(session, watched:, scheduled_at: 30.minutes.from_now.iso8601)
    conditions = watched.map do |watched_session|
      { condition_type: "ao_event",
        configuration: { "event_name" => "session_archived", "watched_session_id" => watched_session.id } }
    end
    conditions << { condition_type: "schedule",
                    configuration: { "scheduled_at" => scheduled_at, "timezone" => "UTC" } } if scheduled_at

    conditions.map do |condition|
      Trigger.create!(
        name: "Wake ##{session.id}",
        status: "enabled",
        agent_root_name: "zimmer",
        prompt_template: "Wake",
        reuse_session: true,
        last_session_id: session.id,
        trigger_conditions_attributes: [ condition ]
      ).trigger_conditions.first
    end
  end

  test "system-recovery resume leaves pending one-time wake-ups armed" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)
    child = sessions(:running)

    conditions = wake_set_for(session, watched: [ child ])
    assert_equal 2, conditions.size

    session.reload
    session.resume_for_system_recovery!

    conditions.each do |condition|
      assert_nil condition.reload.last_triggered_at,
        "a system-recovery resume must not consume wake condition #{condition.id}"
    end
  end

  # The regression test for the stall itself: recovered, ran its turn, and got
  # back to waiting with its wake set intact instead of resting in needs_input.
  test "system-recovery resume returns the session to waiting when a scheduled backstop is armed" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)
    child = sessions(:running)
    conditions = wake_set_for(session, watched: [ child ])

    session.reload
    session.resume_for_system_recovery!
    assert session.waiting?, "the resume queues the turn for a worker"
    assert_equal true, session.reload.metadata["pending_sleep"]

    session.start!
    session.pause!

    assert session.reload.waiting?,
      "a recovered session with wake-ups still armed must go back to sleep, not sit in needs_input"
    conditions.each { |condition| assert_nil condition.reload.last_triggered_at }
  end

  # A lapsed backstop is not a backstop. #preserve_pending_one_time_wakes used to
  # ask only `one_time_schedule?`, so a schedule whose moment had already passed
  # unfired counted as a guarantee and the session was put back to sleep on it —
  # stranded again by the very resume sent to rescue it, which is the loop
  # StrandedSleepRescue would then spend its whole budget on.
  test "system-recovery resume does not re-sleep on a backstop whose moment already passed" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)
    child = sessions(:running)
    wake_set_for(session, watched: [ child ], scheduled_at: 2.hours.ago.utc.iso8601)

    session.reload
    session.resume_for_system_recovery!

    assert_not session.reload.metadata["pending_sleep"],
      "a schedule that already lapsed unfired guarantees nothing, so it must not back a re-sleep"
  end

  # The other side of that line, and production found it before this test did. A
  # backstop that came due seconds ago has NOT lapsed — ScheduleTriggerJob's next
  # tick has simply not reached it. Session 13229's wake came due at 11:20:00 and
  # this branch declared it lapsed at 11:20:08, so the session was told to rest in
  # needs_input; the wake fired for real ten seconds later, into a session that
  # was no longer asleep, and the prompt it carried was lost.
  test "system-recovery resume re-sleeps on a backstop that has only just come due" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)
    child = sessions(:running)
    wake_set_for(session, watched: [ child ], scheduled_at: 8.seconds.ago.utc.iso8601)

    session.reload
    session.resume_for_system_recovery!

    assert_equal true, session.reload.metadata["pending_sleep"],
      "a wake this fresh is being delivered, not lost — the session must go back to sleep for it"
  end

  # Without a scheduled backstop there is nothing guaranteed to fire, and a
  # watched transition that happened during the outage is not replayed. Resting
  # in needs_input keeps the session visible rather than trading a long stall for
  # an indefinite one. The watchers stay armed either way.
  test "system-recovery resume rests in needs_input when only session watchers are armed" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)
    child = sessions(:running)
    conditions = wake_set_for(session, watched: [ child ], scheduled_at: nil)

    session.reload
    session.resume_for_system_recovery!

    assert_not session.reload.metadata["pending_sleep"],
      "no scheduled backstop means no guaranteed wake, so the session must not be put back to sleep"

    session.start!
    session.pause!

    assert session.reload.needs_input?
    conditions.each { |condition| assert_nil condition.reload.last_triggered_at }
  end

  test "resume_for_system_recovery! does not leak the flag into a later deliberate resume" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)
    child = sessions(:running)

    session.reload
    session.resume_for_system_recovery!
    assert_not session.system_recovery_resume

    session.start!
    session.pause!
    conditions = wake_set_for(session, watched: [ child ])

    session.reload
    session.resume!

    conditions.each do |condition|
      assert_not_nil condition.reload.last_triggered_at,
        "a deliberate resume after a recovery must still consume wake condition #{condition.id}"
    end
  end

  # The inverse stall. A backstop whose wall time elapsed during the outage is due
  # the instant recovery resumes the session, so it can fire during the recovery
  # turn and destroy its siblings. Sleeping on the now-stale intent would land the
  # session in waiting with nothing armed and no paused_by — invisible to both
  # recovery sweeps, which is worse than the needs_input stall being fixed.
  test "a preserved re-sleep is dropped when its wake-ups are gone by the end of the turn" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)
    child = sessions(:running)
    conditions = wake_set_for(session, watched: [ child ])

    session.reload
    session.resume_for_system_recovery!
    assert_equal true, session.reload.metadata["pending_sleep"]

    # The backstop fires mid-turn and takes its siblings with it.
    conditions.each { |condition| condition.trigger.destroy! }

    session.start!
    session.pause!

    session.reload
    assert session.needs_input?,
      "with nothing left armed the session must stay visible in needs_input, not sleep into waiting"
    assert_nil session.metadata["pending_sleep"]
    assert_nil session.metadata[SessionStateMachine::PENDING_SLEEP_REQUIRES_WAKE]
  end

  # The deliberate-sleep contract is unchanged: it arms nothing on purpose, so it
  # must never be second-guessed by the conditional re-sleep above.
  test "a deliberate pending_sleep still sleeps the session with nothing armed" do
    session = sessions(:waiting)
    session.update!(status: :running, metadata: { "pending_sleep" => true })

    session.reload.pause!

    assert session.reload.waiting?
    assert_nil session.metadata["pending_sleep"]
  end

  # === The #1172 strand: a scheduled_wake intent that outlived its own turn ===

  # Session 17044's shape, reproduced. It armed a three-event watcher plus a
  # deadline backstop while running, which marks it `pending_sleep`. The watcher
  # fired before the turn pauses, so the wake was QUEUED onto the running session
  # and the whole group was held. The next turn armed nothing, its pause retired
  # the held group — and the leftover intent then slept the session into `waiting`
  # with no trigger left in the world. It sat there 15.5 minutes until
  # StrandedSleepRescue resumed it and paged #alerts.
  test "a woken turn that arms nothing rests in needs_input rather than sleeping on a retired wake set" do
    session = sessions(:waiting)
    session.update!(status: :running)
    child = sessions(:running)

    conditions = wake_set_for(session, watched: [ child ])
    assert_equal true, session.reload.metadata["pending_sleep"],
      "arming a wake against a running session marks it to sleep at the end of that turn"
    assert_equal Sessions::StopRecord::SCHEDULED_WAKE,
      session.metadata[Sessions::StopRecord::PENDING_SLEEP_REASON]

    # The watcher fires into the still-running turn: its condition is spent and
    # AoEventTriggerJob hands the whole group to the requester's next rest.
    watcher = conditions.find { |condition| condition.condition_type == "ao_event" }
    watcher.update!(last_triggered_at: Time.current)
    watcher.trigger.hold_wake_group!
    assert conditions.all? { |condition| condition.trigger.reload.wake_held_at.present? },
      "the fired watcher and its deadline backstop are both held across the woken turn"

    # The woken turn runs and comes to rest having armed nothing.
    session.reload.pause!

    session.reload
    assert session.needs_input?,
      "the turn retired its whole wake set, so the session must rest where the operator can see it"
    assert_equal 0, Trigger.where(last_session_id: session.id, reuse_session: true).count,
      "the held group is retired by this pause"
    assert_nil session.metadata["pending_sleep"]
    assert_nil session.metadata[Sessions::StopRecord::PENDING_SLEEP_REASON]
    assert_nil session.metadata[SessionStateMachine::PENDING_SLEEP_REQUIRES_WAKE]
    assert_not session.awaiting_scheduled_wake?,
      "and it is not left looking like a session asleep on a wake — that is what StrandedSleepRescue pages for"
    # Production ships only WARN and above off the box, so the Rails INFO line is
    # unreadable at exactly the moment somebody asks why this session did not sleep.
    assert session.logs.exists?([ "content LIKE ?", "Did not go back to sleep:%" ]),
      "the drop has to be legible on the session's own timeline"
  end

  # The inverse regression the fix must not cause: a turn that DID deliberately
  # re-arm is a turn that meant to sleep, and must.
  test "a woken turn that re-arms a wake of its own still sleeps" do
    session = sessions(:waiting)
    session.update!(status: :running)
    child = sessions(:running)

    conditions = wake_set_for(session, watched: [ child ])
    watcher = conditions.find { |condition| condition.condition_type == "ao_event" }
    watcher.update!(last_triggered_at: Time.current)
    watcher.trigger.hold_wake_group!

    # The woken turn arms a fresh backstop for itself. It carries no `wake_held_at`,
    # so the retirement below leaves it alone.
    rearmed = wake_set_for(session, watched: [], scheduled_at: 45.minutes.from_now.iso8601).first

    session.reload.pause!

    session.reload
    assert session.waiting?, "a session that re-armed must go back to sleep on what it armed"
    assert_nil rearmed.trigger.reload.wake_held_at
    assert_nil session.metadata["pending_sleep"]
  end

  # The other half of the same warning: a wake IN FLIGHT is not a wake that was
  # lost. SCHEDULE_FIRE_SETTLE is the window in which a due-but-unfired schedule
  # still counts as armed, and reading it as gone would keep a healthy sleeper
  # awake.
  test "a schedule that has just come due still counts as armed and the session sleeps" do
    session = sessions(:waiting)
    session.update!(status: :running)

    wake_set_for(session, watched: [], scheduled_at: 1.minute.ago.iso8601)

    session.reload.pause!

    assert session.reload.waiting?,
      "a schedule a minute overdue is a wake ScheduleTriggerJob has not reached yet, not a lost one"
  end

  test "a schedule whose moment passed long ago is not armed and the session rests in needs_input" do
    session = sessions(:waiting)
    session.update!(status: :running)

    wake_set_for(
      session, watched: [],
      scheduled_at: (SessionStateMachine::SCHEDULE_FIRE_SETTLE.ago - 5.minutes).iso8601
    )

    session.reload.pause!

    assert session.reload.needs_input?,
      "past the settle window the wake is not coming, and sleeping on it is the #855 strand"
  end

  # The reason stamp is what scopes the guard, so the dormancies the platform
  # imposes must be untouched by it. Refusing to sleep one of these would run a
  # session that was deliberately stood down.
  test "a spot-pause pending_sleep still sleeps the session with nothing armed" do
    session = sessions(:waiting)
    session.update!(
      status: :running,
      metadata: Sessions::StopRecord.pending_sleep(Sessions::StopRecord::SPOT_PAUSE)
    )

    session.reload.pause!

    assert session.reload.waiting?
    assert_nil session.metadata["pending_sleep"]
  end

  test "resume_for_system_recovery! is a no-op on a session that cannot resume" do
    session = sessions(:waiting)
    session.update!(status: :running)

    session.reload
    assert_not session.resume_for_system_recovery!
    assert session.reload.running?
  end

  test "resume does not cancel recurring schedule conditions" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)

    trigger = Trigger.create!(
      name: "Recurring",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Recurring",
      reuse_session: true,
      last_session_id: session.id,
      trigger_conditions_attributes: [
        { condition_type: "schedule", configuration: { "interval" => 1, "unit" => "hours", "timezone" => "UTC" } }
      ]
    )
    condition = trigger.trigger_conditions.first
    assert_nil condition.last_triggered_at

    session.reload
    session.resume!

    condition.reload
    assert_nil condition.last_triggered_at, "Recurring schedule condition should NOT be cancelled by resume"
  end

  test "resume does not cancel conditions on disabled triggers" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)

    trigger = Trigger.create!(
      name: "Disabled wake",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Wake",
      reuse_session: true,
      last_session_id: session.id,
      trigger_conditions_attributes: [
        { condition_type: "schedule", configuration: { "scheduled_at" => 1.hour.from_now.iso8601, "timezone" => "UTC" } }
      ]
    )
    trigger.disable!
    condition = trigger.trigger_conditions.first

    session.reload
    session.resume!

    condition.reload
    assert_nil condition.last_triggered_at, "Conditions on disabled triggers should not be touched"
  end

  test "resume does not cancel conditions targeting a different session" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)

    other_session = Session.create!(git_root: "https://github.com/test/repo", agent_runtime: "claude_code", branch: "main", status: :needs_input)

    trigger = Trigger.create!(
      name: "Per-other-session wake",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Wake",
      reuse_session: true,
      last_session_id: other_session.id,
      trigger_conditions_attributes: [
        { condition_type: "schedule", configuration: { "scheduled_at" => 1.hour.from_now.iso8601, "timezone" => "UTC" } }
      ]
    )
    condition = trigger.trigger_conditions.first

    session.reload
    session.resume!

    condition.reload
    assert_nil condition.last_triggered_at, "Conditions for other sessions should not be touched"
  end

  test "resume does not re-cancel already-fired conditions" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)

    trigger = Trigger.create!(
      name: "Per-session wake",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Wake",
      reuse_session: true,
      last_session_id: session.id,
      trigger_conditions_attributes: [
        { condition_type: "schedule", configuration: { "scheduled_at" => 1.hour.from_now.iso8601, "timezone" => "UTC" } }
      ]
    )
    condition = trigger.trigger_conditions.first
    original_time = 1.hour.ago
    condition.update!(last_triggered_at: original_time)

    session.reload
    session.resume!

    condition.reload
    assert_in_delta original_time.to_f, condition.last_triggered_at.to_f, 1.0, "Already-fired conditions should not be re-stamped"
  end

  # === clear_pending_sleep ===

  test "resume clears pending_sleep flag from metadata" do
    session = sessions(:needs_input)
    session.update!(metadata: (session.metadata || {}).merge("pending_sleep" => true))
    assert_equal true, session.reload.metadata["pending_sleep"]

    session.resume!

    session.reload
    assert_nil session.metadata["pending_sleep"], "Resume should clear pending_sleep to prevent stale auto-sleep on next pause"
  end

  test "resume leaves metadata intact when pending_sleep is not set" do
    session = sessions(:needs_input)
    session.update!(metadata: { "other_key" => "value" })

    session.resume!

    session.reload
    assert_equal "value", session.metadata["other_key"]
  end

  # === Zimmer Event firing on transitions ===
  #
  # fire_ao_event_triggers uses ActiveRecord.after_all_transactions_commit,
  # which defers job enqueueing until the outermost transaction commits. In
  # Rails tests with transactional fixtures, that never happens, so we stub
  # the API to call the block immediately.

  test "ActiveRecord.after_all_transactions_commit API exists" do
    # Regression guard: a previous version of fire_ao_event_triggers called
    # connection.after_transaction_commit, which does not exist on
    # PostgreSQLAdapter. The NoMethodError was silently rescued, so the job
    # was never enqueued in production. Assert the real API is available.
    assert ActiveRecord.respond_to?(:after_all_transactions_commit),
      "ActiveRecord.after_all_transactions_commit must be available (Rails 7.2+ API used by fire_ao_event_triggers)"
  end

  test "pause transition enqueues AoEventTriggerJob with session_needs_input" do
    session = sessions(:waiting)
    session.update!(status: :running)

    ActiveRecord.stubs(:after_all_transactions_commit).yields

    assert_enqueued_with(
      job: AoEventTriggerJob,
      args: [ "session_needs_input", session.id, session.needs_input_transition_count + 1 ]
    ) do
      session.pause!
    end
  end

  test "the session_needs_input wake is held for the settle window, unlike the terminal events" do
    session = sessions(:waiting)
    session.update!(status: :running)

    ActiveRecord.stubs(:after_all_transactions_commit).yields

    assert_enqueued_with(
      job: AoEventTriggerJob,
      at: SessionStateMachine::NEEDS_INPUT_SETTLE_WINDOW.from_now
    ) do
      session.pause!
    end

    # Terminal events cannot flap, so they are not delayed.
    other = sessions(:running)
    assert_enqueued_with(job: AoEventTriggerJob, args: [ "session_failed", other.id ]) do
      other.fail!
    end
  end

  test "a failed counter bump skips the push rather than sending it ungated" do
    session = sessions(:waiting)
    session.update!(status: :running, push_notifications_enabled: true)
    session.stubs(:merge_custom_metadata!).raises(StandardError, "database is unhappy")

    ActiveRecord.stubs(:after_all_transactions_commit).yields

    # SendPushNotificationJob#stale_needs_input_transition? does not gate at all
    # on a nil marker, so an un-markered push would fire 60s later whatever the
    # session did in between. Before the counter had two consumers, a failed bump
    # meant no push; it still does.
    assert_no_enqueued_jobs(only: SendPushNotificationJob) do
      assert_nothing_raised { session.pause! }
    end
    assert_equal :needs_input, session.status.to_sym

    # The wake is still emitted — it settles on state, which the failed bump did
    # not touch.
    assert_enqueued_jobs 1, only: AoEventTriggerJob
  end

  test "one pause bumps the needs_input counter exactly once" do
    session = sessions(:waiting)
    session.update!(status: :running, push_notifications_enabled: true)
    before = session.needs_input_transition_count

    ActiveRecord.stubs(:after_all_transactions_commit).yields
    session.pause!

    assert_equal before + 1, session.reload.needs_input_transition_count,
      "the wake fan-out and the push notification share one counter; two bumps would " \
      "make each one's marker stale to the other and suppress both"
  end

  # === Which pauses announce themselves (issue #328) ===
  #
  # `running → needs_input` covers several unrelated situations, and only some of
  # them mean "a person is now needed here". The announcement — the settled wake
  # plus the debounced push — is what tells the world, and a fired one-time wake
  # destroys its siblings, so announcing a pause that is about to undo itself costs
  # every watcher its whole wake set.
  #
  # NEEDS_INPUT_SETTLE_WINDOW does not cover the recovery pause: the boundaries it
  # suppresses leave `needs_input` inside the window, and a recovery pause sits
  # there until a five-minute cron reaches it. Three branches, kept apart on
  # purpose: an ordinary pause announces, a recovery pause does not, and a
  # status-summary fork skips the whole block in favour of being harvested.

  test "a recovery pause does not wake session_needs_input watchers" do
    session = sessions(:waiting)
    session.update!(status: :running, metadata: { "paused_by" => "recovery" })

    ActiveRecord.stubs(:after_all_transactions_commit).yields

    assert_no_enqueued_jobs(only: AoEventTriggerJob) do
      session.pause!
    end

    assert session.reload.needs_input?,
      "only the announcement is suppressed — the state transition must still happen"
    assert session.resting_in_needs_input?,
      "and the settle window would not have saved us: the session is still sitting here"
  end

  test "a recovery pause does not enqueue the needs_input push notification" do
    session = sessions(:waiting)
    session.update!(
      status: :running,
      push_notifications_enabled: true,
      metadata: { "paused_by" => "recovery" }
    )

    assert_no_enqueued_jobs(only: SendPushNotificationJob) do
      session.pause!
    end
  end

  # The bump is what supersedes an earlier pause's still-pending settled event. A
  # session that recovery-pauses inside that window has churned, so leaving the
  # counter alone would let the older event pass its own settle check and fire.
  test "a recovery pause still bumps the transition counter" do
    session = sessions(:waiting)
    session.update!(status: :running, metadata: { "paused_by" => "recovery" })
    before = session.needs_input_transition_count

    session.pause!

    assert_equal before + 1, session.reload.needs_input_transition_count
  end

  test "a recovery pause still does the pause's bookkeeping" do
    session = sessions(:waiting)
    session.update!(
      status: :running,
      metadata: { "paused_by" => "recovery", "auto_generated_title" => true }
    )

    assert_enqueued_with(job: SessionTitleJob, args: [ session.id ]) do
      session.pause!
    end

    assert session.logs.where(content: "[State Machine] Session paused, waiting for input").exists?
    assert_nil session.reload.running_job_id
  end

  # The carve-out reads `paused_by == "recovery"` exactly, not "anything that is not
  # a turn ending". A human hitting Pause is a real stop and a watcher wants to know
  # about it; only the recovery sweeps promise to undo their own pause.
  test "a user-initiated pause still announces itself" do
    session = sessions(:waiting)
    session.update!(status: :running, push_notifications_enabled: true, metadata: { "paused_by" => "user" })

    ActiveRecord.stubs(:after_all_transactions_commit).yields

    marker = session.needs_input_transition_count + 1
    assert_enqueued_with(job: AoEventTriggerJob, args: [ "session_needs_input", session.id, marker ]) do
      assert_enqueued_jobs 1, only: SendPushNotificationJob do
        session.pause!
      end
    end
  end

  test "an ordinary end-of-turn pause announces itself to watchers and to the human" do
    session = sessions(:waiting)
    session.update!(status: :running, push_notifications_enabled: true)

    ActiveRecord.stubs(:after_all_transactions_commit).yields

    marker = session.needs_input_transition_count + 1
    assert_enqueued_with(job: AoEventTriggerJob, args: [ "session_needs_input", session.id, marker ]) do
      assert_enqueued_jobs 1, only: SendPushNotificationJob do
        session.pause!
      end
    end
  end

  test "a status-summary fork pause is harvested rather than announced" do
    source = sessions(:needs_input)
    session = sessions(:waiting)
    session.update!(
      status: :running,
      push_notifications_enabled: true,
      metadata: { SessionStatusSummaryGenerator::FORK_MARKER => source.id }
    )

    ActiveRecord.stubs(:after_all_transactions_commit).yields

    assert session.status_summary_fork?, "the fixture must actually be a fork"

    assert_enqueued_jobs 1, only: SessionStatusSummaryHarvestJob do
      assert_no_enqueued_jobs(only: [ AoEventTriggerJob, SendPushNotificationJob ]) do
        session.pause!
      end
    end
  end

  # === resting_in_needs_input? — what makes a pause a REST rather than a boundary ===

  test "resting_in_needs_input? asks about status, and only status" do
    session = sessions(:needs_input)
    assert session.resting_in_needs_input?

    session.update!(status: :running)
    assert_not session.resting_in_needs_input?, "a running session is not resting"

    session.update!(status: :waiting)
    assert_not session.resting_in_needs_input?,
      "a session that slept on its own wake is not resting — this is the flap"

    # The two richer disqualifiers considered are deliberately absent. Each can
    # only still be true when the settle window closes if the thing that was going
    # to move the session has failed: `sleep!` raised, or the drain gave up. Those
    # sessions ARE stuck at rest, and since `pause` only fires from `running`,
    # nothing re-emits this event — suppressing would lose the wake, not delay it.
    session.update!(status: :needs_input, metadata: (session.metadata || {}).merge("pending_sleep" => true))
    assert session.resting_in_needs_input?,
      "a sleep intent that outlived the pause callback means sleep! raised — that is a stuck rest"

    session.update!(metadata: session.metadata.except("pending_sleep"))
    session.enqueued_messages.create!(content: "follow up", position: 1)
    assert session.resting_in_needs_input?,
      "a message still queued at settle time means the drain has not landed — also a stuck rest"
  end

  test "fail transition enqueues AoEventTriggerJob with session_failed" do
    session = sessions(:waiting)
    session.update!(status: :running)

    ActiveRecord.stubs(:after_all_transactions_commit).yields

    assert_enqueued_with(job: AoEventTriggerJob, args: [ "session_failed", session.id ]) do
      session.fail!
    end
  end

  test "archive transition enqueues AoEventTriggerJob with session_archived" do
    session = sessions(:waiting)
    session.update!(status: :needs_input)

    ActiveRecord.stubs(:after_all_transactions_commit).yields

    assert_enqueued_with(job: AoEventTriggerJob, args: [ "session_archived", session.id ]) do
      session.archive!
    end
  end

  # === Archive cleanup of watched-session ao_event triggers ===

  test "archive deletes ao_event triggers scoped to this session" do
    watched = sessions(:needs_input)
    watched.update!(is_autonomous: true)

    trigger = Trigger.create!(
      name: "Wake on watched needs_input",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Watched session reached state",
      trigger_conditions_attributes: [
        {
          condition_type: "ao_event",
          configuration: { "event_name" => "session_needs_input", "watched_session_id" => watched.id }
        }
      ]
    )

    assert Trigger.where(id: trigger.id).exists?

    watched.archive!

    assert_not Trigger.where(id: trigger.id).exists?, "Archive should destroy watched-session ao_event trigger"
  end

  test "archive does not delete broadcast (no watched_session_id) ao_event triggers" do
    session = sessions(:needs_input)
    session.update!(is_autonomous: true)

    trigger = Trigger.create!(
      name: "Broadcast needs_input handler",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Some session needs input",
      trigger_conditions_attributes: [
        { condition_type: "ao_event", configuration: { "event_name" => "session_needs_input" } }
      ]
    )

    session.archive!

    assert Trigger.where(id: trigger.id).exists?, "Archive should not destroy broadcast triggers"
  end

  test "archive does not delete ao_event triggers watching a different session" do
    archived = sessions(:needs_input)
    other = sessions(:waiting)
    other.update!(is_autonomous: true)

    trigger = Trigger.create!(
      name: "Wake on other session",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Other session reached state",
      trigger_conditions_attributes: [
        {
          condition_type: "ao_event",
          configuration: { "event_name" => "session_needs_input", "watched_session_id" => other.id }
        }
      ]
    )

    archived.archive!

    assert Trigger.where(id: trigger.id).exists?, "Archive should leave triggers scoped to other sessions intact"
  end

  test "archive does NOT destroy watched-session ao_event triggers scoped to session_archived" do
    # Regression guard: cleanup_watched_session_ao_event_triggers runs synchronously
    # in the archive callback, while AoEventTriggerJob is enqueued via
    # after_all_transactions_commit and runs after. If cleanup destroys the
    # session_archived condition before the job runs, the wake never fires.
    # The cleanup MUST skip session_archived conditions; the job's own
    # one_time_reuse_trigger? cleanup will delete the trigger after firing.
    watched = sessions(:needs_input)
    watched.update!(is_autonomous: true)

    trigger = Trigger.create!(
      name: "Wake on watched archive",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Watched session was archived: {{event}}",
      trigger_conditions_attributes: [
        {
          condition_type: "ao_event",
          configuration: { "event_name" => "session_archived", "watched_session_id" => watched.id }
        }
      ]
    )
    condition = trigger.trigger_conditions.first

    watched.archive!

    assert TriggerCondition.where(id: condition.id).exists?,
      "session_archived condition must survive synchronous cleanup so the job can fire it"
    assert Trigger.where(id: trigger.id).exists?,
      "Trigger must survive so AoEventTriggerJob can fire and then auto-destroy it"
  end

  test "archive cleanup preserves session_archived condition while destroying session_needs_input siblings" do
    # When a trigger has both a session_needs_input watcher and a session_archived
    # watcher for the SAME watched session, archiving should clean up the stale
    # needs_input one but preserve the archived one (which is firing right now).
    watched = sessions(:needs_input)
    watched.update!(is_autonomous: true)

    needs_input_trigger = Trigger.create!(
      name: "Wake on needs_input",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "needs_input: {{event}}",
      trigger_conditions_attributes: [
        {
          condition_type: "ao_event",
          configuration: { "event_name" => "session_needs_input", "watched_session_id" => watched.id }
        }
      ]
    )
    archived_trigger = Trigger.create!(
      name: "Wake on archive",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "archived: {{event}}",
      trigger_conditions_attributes: [
        {
          condition_type: "ao_event",
          configuration: { "event_name" => "session_archived", "watched_session_id" => watched.id }
        }
      ]
    )

    watched.archive!

    assert_not Trigger.where(id: needs_input_trigger.id).exists?,
      "session_needs_input watcher should still be cleaned up — that event won't fire on an archived session"
    assert Trigger.where(id: archived_trigger.id).exists?,
      "session_archived watcher must survive synchronous cleanup so the job can fire it"
  end

  test "archive preserves multi-condition trigger and destroys only the matching condition" do
    # When the watched session is archived but the trigger has OTHER conditions
    # (slack, recurring schedule, broadcast ao_event), preserve the trigger and
    # only remove the now-stale watched-session condition. Otherwise we'd
    # silently nuke a Slack channel monitor just because someone archived an
    # unrelated watched session.
    watched = sessions(:needs_input)
    watched.update!(is_autonomous: true)

    trigger = Trigger.create!(
      name: "Multi-condition trigger",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Triggered: {{event}} {{link}}",
      trigger_conditions_attributes: [
        {
          condition_type: "ao_event",
          configuration: { "event_name" => "session_needs_input", "watched_session_id" => watched.id }
        },
        {
          condition_type: "slack",
          configuration: { "channel_id" => "C0TEST", "channel_name" => "test", "event_type" => "new_message" }
        }
      ]
    )
    scoped_condition = trigger.trigger_conditions.find { |c| c.condition_type == "ao_event" }
    slack_condition = trigger.trigger_conditions.find { |c| c.condition_type == "slack" }

    watched.archive!

    assert Trigger.where(id: trigger.id).exists?,
      "Trigger should survive when it has non-watched conditions"
    assert_not TriggerCondition.where(id: scoped_condition.id).exists?,
      "Watched-session condition should be destroyed"
    assert TriggerCondition.where(id: slack_condition.id).exists?,
      "Sibling slack condition should survive"
  end

  test "resume cancels pending session-scoped ao_event conditions targeting this session" do
    # Mirrors the schedule-cancellation behavior: when a target session resumes
    # via any path, pending one-time wake-ups targeting it should be consumed
    # so they don't fire again on an already-active session.
    target_session = sessions(:waiting)
    target_session.update!(status: :needs_input)

    watched_session = Session.create!(
      git_root: "https://github.com/test/repo",
      agent_runtime: "claude_code",
      branch: "main",
      status: :needs_input,
      is_autonomous: true
    )

    trigger = Trigger.create!(
      name: "Wake target on watched needs_input",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Watched reached: {{event}}",
      reuse_session: true,
      last_session_id: target_session.id,
      trigger_conditions_attributes: [
        {
          condition_type: "ao_event",
          configuration: { "event_name" => "session_needs_input", "watched_session_id" => watched_session.id }
        }
      ]
    )
    condition = trigger.trigger_conditions.first
    assert_nil condition.last_triggered_at

    target_session.reload
    target_session.resume!

    condition.reload
    assert_not_nil condition.last_triggered_at,
      "Resume should consume pending session-scoped ao_event condition"
  end

  test "resume does not cancel broadcast (no watched_session_id) ao_event conditions" do
    target_session = sessions(:waiting)
    target_session.update!(status: :needs_input)

    trigger = Trigger.create!(
      name: "Broadcast handler with target",
      status: "enabled",
      agent_root_name: "zimmer",
      prompt_template: "Some session needs input: {{event}}",
      reuse_session: true,
      last_session_id: target_session.id,
      trigger_conditions_attributes: [
        { condition_type: "ao_event", configuration: { "event_name" => "session_needs_input" } }
      ]
    )
    condition = trigger.trigger_conditions.first

    target_session.reload
    target_session.resume!

    condition.reload
    assert_nil condition.last_triggered_at,
      "Broadcast ao_event conditions should keep firing across many sessions, not be cancelled by one resume"
  end

  # --- Stranded elicitation block reconciliation -----------------------------

  test "clear_stale_elicitation_block! clears a stale marker and leaves the session in needs_input" do
    session = sessions(:running)
    elicitation = create_blocking_elicitation(session)
    assert_equal "needs_input", session.reload.status
    assert session.blocked_on_elicitation?, "Active elicitation should have blocked the session"

    # Strand it: mark the elicitation resolved/expired WITHOUT firing the
    # after_commit that would normally clear the marker (update_column bypasses
    # callbacks). This reproduces a missed reactive reconciliation.
    elicitation.update_column(:status, "expired")

    assert session.reload.clear_stale_elicitation_block!, "Should report that a stale marker was cleared"
    assert_not session.reload.blocked_on_elicitation?, "Stale marker should be cleared"
    assert_equal "needs_input", session.reload.status,
      "A stranded/expired block should stay in needs_input, not flip to running"
  end

  test "clear_stale_elicitation_block! reloads under lock, preserving a concurrent metadata write on the shared json column" do
    session = sessions(:running)
    elicitation = create_blocking_elicitation(session)
    assert session.reload.blocked_on_elicitation?
    elicitation.update_column(:status, "expired") # strand: marker set, none active

    # Simulate a concurrent writer committing a DIFFERENT metadata key after this
    # in-memory object was loaded. metadata is a single json column, so clearing
    # the marker off a stale in-memory hash would drop this key. with_lock reloads
    # the committed row first, so the unrelated key survives.
    Session.find(session.id).update_column(:metadata, session.metadata.merge("pending_sleep" => true))

    assert session.clear_stale_elicitation_block!, "stale marker should be cleared"
    reloaded = session.reload
    assert_not reloaded.blocked_on_elicitation?, "stale elicitation marker cleared"
    assert_equal true, reloaded.metadata["pending_sleep"],
      "concurrent metadata write must survive the reload-before-clear"
  end

  test "clear_stale_elicitation_block! is a no-op while an active elicitation still exists" do
    session = sessions(:running)
    create_blocking_elicitation(session)
    assert_equal "needs_input", session.reload.status
    assert session.blocked_on_elicitation?

    assert_not session.reload.clear_stale_elicitation_block!,
      "Must not clear a block that is still backed by an active elicitation"
    assert session.reload.blocked_on_elicitation?, "Active elicitation must keep the block in place"
  end

  test "clear_stale_elicitation_block! is a no-op when no marker is set" do
    session = sessions(:running)
    assert_not session.blocked_on_elicitation?
    assert_not session.clear_stale_elicitation_block!
  end

  test "clear_stale_elicitation_block! surfaces the lost round-trip instead of a silently idle session" do
    session = sessions(:running)
    elicitation = create_blocking_elicitation(session)
    assert_equal "needs_input", session.reload.status
    elicitation.update_column(:status, "expired") # strand: marker set, none active

    session.reload.clear_stale_elicitation_block!

    session.reload
    assert session.lost_elicitation?,
      "a session parked in needs_input must say WHY, not just drop the phantom marker"
    assert_equal "stranded", session.lost_elicitation["reason"]
    assert_equal elicitation.request_id, session.lost_elicitation["request_id"]
    assert_equal "needs_input", session.status
    assert_match(/round-trip lost/i, session.logs.order(:id).last.content)
  end

  test "clear_stale_elicitation_block! does not raise a banner on a session whose agent never stopped" do
    session = sessions(:running)
    elicitation = create_blocking_elicitation(session)
    assert_equal "needs_input", session.reload.status
    elicitation.update_column(:status, "expired")
    # A swallowed InvalidTransition can leave the marker on a session that is back
    # to running. Nothing is waiting on the user there, so nothing should be shown.
    session.reload.update_column(:status, "running")

    session.reload.clear_stale_elicitation_block!

    session.reload
    assert_not session.blocked_on_elicitation?, "the stale marker is still cleared"
    assert_not session.lost_elicitation?, "a live session has nothing for the user to act on"
  end

  test "lost_elicitation_at survives a malformed stored timestamp" do
    session = sessions(:running)
    session.update_column(:metadata, { "lost_elicitation" => { "reason" => "stranded", "at" => "not-a-time" } })

    assert session.reload.lost_elicitation?
    assert_nil session.lost_elicitation_at,
      "a bad stored value must render as an absent timestamp, not raise inside a Turbo broadcast"
  end

  test "resuming a session clears the lost elicitation banner" do
    session = sessions(:running)
    session.record_lost_elicitation!(reason: "stranded")
    session.update_column(:status, "needs_input")
    assert session.reload.lost_elicitation?

    session.resume!

    assert_not session.reload.lost_elicitation?
  end

  test "blocked_on_elicitation scope selects only sessions carrying the marker" do
    blocked = sessions(:running)
    create_blocking_elicitation(blocked)
    assert blocked.reload.blocked_on_elicitation?

    assert_includes Session.blocked_on_elicitation.to_a, blocked
    assert_not_includes Session.blocked_on_elicitation.to_a, sessions(:waiting)
  end

  # ===========================================================================
  # Swallowed side effects announce themselves (#73)
  # ===========================================================================

  # The trade the bare rescues make is still the right one: a broken side effect
  # must not wedge a session mid-transition. What changed is that the ones that
  # leave inconsistent persistent state now page instead of only logging.
  test "a swallowed side effect that leaves inconsistent state raises an alert" do
    session = sessions(:running)
    session.update!(status: :running, running_job_id: "job-123")

    session.stubs(:update_column).raises(StandardError, "database is unhappy")
    run_deferred_commit_callbacks_inline

    alerted = []
    ErrorReporter.stubs(:report_exception).with do |error, **opts|
      alerted << [ opts[:context][:title], opts[:context][:source], error, opts[:context][:session_id] ]
      true
    end

    session.pause!

    assert_equal :needs_input, session.status.to_sym,
      "the transition must still complete — swallowing is the whole point"
    cleanup = alerted.find { |_title, source, _error, _id| source == "SessionStateMachine#cleanup_running_job" }
    assert cleanup, "expected cleanup_running_job to page, got: #{alerted.inspect}"
    assert_equal "Session state-machine side effect failed", cleanup[0]
    assert_equal "database is unhappy", cleanup[2].message,
      "the exception itself is reported, so GlitchTip gets its backtrace"
    assert_equal session.id, cleanup[3]
  end

  # Grouping is by exception and stack (GlitchTip's default), not by session: a sick
  # database hits this for every session in flight and must collapse into one issue.
  # The session id rides in the context instead.
  test "the side-effect report identifies the callback and carries the session in context" do
    run_deferred_commit_callbacks_inline
    reported = []
    ErrorReporter.stubs(:report_exception).with do |_error, **opts|
      reported << [ opts[:context][:source], opts[:context][:session_id] ]
      true
    end

    sessions_under_test = [ sessions(:running), sessions(:active_session) ]
    sessions_under_test.each do |session|
      session.update!(status: :running, running_job_id: "job-#{session.id}")
      session.stubs(:update_column).raises(StandardError, "database is unhappy")
      session.pause!
    end

    cleanup = reported.select { |source, _id| source == "SessionStateMachine#cleanup_running_job" }
    assert_equal 2, cleanup.size
    assert_equal sessions_under_test.map(&:id).sort, cleanup.map(&:last).sort,
      "each report names its own session, so one issue still tells you how many are affected"
  end

  # The other half of the split. Push delivery is best-effort by construction and
  # the failed session is on the homepage queue regardless, so it stays log-only —
  # adding a second alert path to an event that already self-heals is just noise.
  test "a best-effort side effect failure stays log-only" do
    session = sessions(:running)
    session.update!(status: :running)

    run_deferred_commit_callbacks_inline
    SendPushNotificationJob.stubs(:perform_later).raises(StandardError, "queue is down")
    ErrorReporter.expects(:report_message).never

    session.fail!

    assert_equal :failed, session.status.to_sym
  end

  # These rescues run inside AASM `after` blocks, so an exception escaping the
  # reporter would abort the transition mid-flight — the exact wedge the bare
  # rescues exist to prevent.
  test "a broken logger cannot wedge a transition through the reporter" do
    session = sessions(:running)
    session.update!(status: :running, running_job_id: "job-123")
    session.stubs(:update_column).raises(StandardError, "database is unhappy")
    Rails.logger.stubs(:error).raises(StandardError, "logger is broken")
    ErrorReporter.stubs(:report_exception)

    assert_nothing_raised { session.pause! }
    assert_equal :needs_input, session.status.to_sym
  end

  # A report that cannot be sent must not become a second way for the transition to
  # blow up. This covers the ErrorReporter half; the test above covers the logger
  # half.
  test "a broken ErrorReporter cannot wedge a transition" do
    session = sessions(:running)
    session.update!(status: :running, running_job_id: "job-123")
    session.stubs(:update_column).raises(StandardError, "database is unhappy")
    run_deferred_commit_callbacks_inline
    ErrorReporter.stubs(:report_exception).raises(StandardError, "glitchtip is on fire")

    assert_nothing_raised { session.pause! }
    assert_equal :needs_input, session.status.to_sym
  end

  private

  # The alert is posted from an after_all_transactions_commit block so the Slack
  # round trip happens outside the transition's transaction. Transactional tests
  # never commit, so the block would never run — this makes it run inline, which
  # is exactly what production does when no transaction is open.
  def run_deferred_commit_callbacks_inline
    ActiveRecord.stubs(:after_all_transactions_commit).yields
  end

  def create_blocking_elicitation(session)
    Elicitation.create!(
      session: session,
      request_id: "req-#{SecureRandom.hex(8)}",
      mode: "form",
      message: "Blocking elicitation",
      requested_schema: { "type" => "object" },
      meta: {},
      expires_at: 1.hour.from_now
    )
  end

  test "a resume across a poisoned connection reports the real cause once, not four consequences" do
    # The #924 regression, end to end.
    #
    # `record_experimental_setting_flags` reads app_settings inside the resume
    # transition's transaction. When that SELECT failed — a worker connection
    # holding a cached plan across an app_settings migration — the read was
    # swallowed, the transition carried on across a connection Postgres had
    # already given up on, and the three callbacks after it each rescued their own
    # `InFailedSqlTransaction` and logged it. Production got four ERROR records
    # naming only consequences, and no record at all of the statement that failed.
    #
    # What must happen instead: the first failure escapes, the transition aborts,
    # and the error that reaches the caller is the one that actually happened.
    session = sessions(:waiting)
    session.update!(status: :needs_input, session_id: SecureRandom.uuid)

    poison = ->(*) { ActiveRecord::Base.connection.execute("SELECT no_such_column_anywhere") }

    # Four ERROR records is what #924 cost, and three of the callbacks that
    # produced them page. None of them may fire.
    ErrorReporter.expects(:report_exception).never

    log_output = StringIO.new
    original_logger = Rails.logger
    Rails.logger = Logger.new(log_output)

    begin
      error = assert_raises(ActiveRecord::StatementInvalid) do
        ActiveRecord::Base.transaction(requires_new: true) do
          AppSetting.stub(:order, poison) { session.resume! }
        end
      end

      assert_kind_of PG::UndefinedColumn, error.cause,
        "the caller must see the statement that actually failed, not the InFailedSqlTransaction it caused"
    ensure
      Rails.logger = original_logger
    end

    logged = log_output.string

    assert_match(
      /\[AppSetting\] ExperimentalSettingsRegistry could not read the settings row/, logged,
      "the originating failure has to exist in the logs at all, naming its caller — that is what #924 cost a full triage"
    )
    assert_equal 1, logged.scan(/could not read the settings row/).length,
      "one failed SELECT, one line: a second rescue reporting it again is a smaller copy of #924"

    [ "mark_notifications_stale", "cancel_pending_one_time_wake_triggers", "log_state_change" ].each do |callback|
      refute_match(
        /Failed to #{callback}/, logged,
        "#{callback} must not run — and must not page — on a transaction that is already going to roll back"
      )
    end

    assert_equal "needs_input", session.reload.status,
      "the transition rolled back, so the session is where it was"
  end
end
