# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

class ElicitationTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @session = sessions(:elicitation_session)
  end

  # === Validations ===

  test "valid with all required attributes" do
    elicitation = Elicitation.new(
      session: @session,
      request_id: "unique-req-#{SecureRandom.hex(4)}",
      mode: "form",
      message: "Confirm action",
      requested_schema: { "type" => "object" },
      status: "pending",
      expires_at: 10.minutes.from_now
    )
    assert elicitation.valid?
  end

  test "invalid without request_id" do
    elicitation = Elicitation.new(
      session: @session,
      mode: "form",
      message: "Confirm",
      requested_schema: {}
    )
    assert_not elicitation.valid?
    assert_includes elicitation.errors[:request_id], "can't be blank"
  end

  test "invalid with duplicate request_id" do
    existing = create_pending_elicitation
    elicitation = Elicitation.new(
      session: @session,
      request_id: existing.request_id,
      mode: "form",
      message: "Confirm",
      requested_schema: {}
    )
    assert_not elicitation.valid?
    assert_includes elicitation.errors[:request_id], "has already been taken"
  end

  test "invalid without mode" do
    elicitation = Elicitation.new(
      session: @session,
      request_id: "req-#{SecureRandom.hex(4)}",
      message: "Confirm",
      requested_schema: {}
    )
    assert_not elicitation.valid?
    assert_includes elicitation.errors[:mode], "can't be blank"
  end

  test "invalid with unsupported mode" do
    elicitation = Elicitation.new(
      session: @session,
      request_id: "req-#{SecureRandom.hex(4)}",
      mode: "unsupported_mode",
      message: "Confirm",
      requested_schema: {}
    )
    assert_not elicitation.valid?
    assert_includes elicitation.errors[:mode], "is not included in the list"
  end

  test "invalid without message" do
    elicitation = Elicitation.new(
      session: @session,
      request_id: "req-#{SecureRandom.hex(4)}",
      mode: "form",
      requested_schema: {}
    )
    assert_not elicitation.valid?
    assert_includes elicitation.errors[:message], "can't be blank"
  end

  test "invalid with unsupported status" do
    elicitation = Elicitation.new(
      session: @session,
      request_id: "req-#{SecureRandom.hex(4)}",
      mode: "form",
      message: "Confirm",
      requested_schema: {},
      status: "invalid_status"
    )
    assert_not elicitation.valid?
    assert_includes elicitation.errors[:status], "is not included in the list"
  end

  # === Scopes ===

  test "pending scope returns only pending elicitations" do
    pending = create_pending_elicitation
    resolved = create_resolved_elicitation

    results = Elicitation.pending
    assert_includes results, pending
    assert_not_includes results, resolved
  end

  test "active scope returns pending elicitations not yet expired" do
    pending = create_pending_elicitation
    expired = create_expired_elicitation

    results = Elicitation.active
    assert_includes results, pending
    assert_not_includes results, expired
  end

  test "expired_pending scope returns pending elicitations past expiration" do
    expired = create_expired_elicitation
    pending = create_pending_elicitation

    results = Elicitation.expired_pending
    assert_includes results, expired
    assert_not_includes results, pending
  end

  test "for_session scope returns elicitations for a given session" do
    create_pending_elicitation
    results = Elicitation.for_session(@session)
    assert results.all? { |e| e.session_id == @session.id }
  end

  # === Instance Methods ===

  test "pending? returns true for pending status" do
    assert create_pending_elicitation.pending?
  end

  test "pending? returns false for resolved status" do
    assert_not create_resolved_elicitation.pending?
  end

  test "resolved? returns true for non-pending status" do
    assert create_resolved_elicitation.resolved?
  end

  test "resolved? returns false for pending status" do
    assert_not create_pending_elicitation.resolved?
  end

  test "expired? returns true when past expiration" do
    assert create_expired_elicitation.expired?
  end

  test "expired? returns false when before expiration" do
    assert_not create_pending_elicitation.expired?
  end

  # === resolve! ===

  test "resolve! transitions from pending to accept with content" do
    elicitation = create_pending_elicitation

    elicitation.resolve!(action: "accept", content: { "confirmed" => true })

    assert_equal "accept", elicitation.status
    assert_equal({ "confirmed" => true }, elicitation.response_content)
    assert_not_nil elicitation.responded_at
  end

  test "resolve! transitions from pending to decline without content" do
    elicitation = create_pending_elicitation

    elicitation.resolve!(action: "decline")

    assert_equal "decline", elicitation.status
    assert_nil elicitation.response_content
    assert_not_nil elicitation.responded_at
  end

  test "resolve! raises when not pending" do
    elicitation = create_resolved_elicitation

    assert_raises(RuntimeError, "Cannot resolve a non-pending elicitation") do
      elicitation.resolve!(action: "decline")
    end
  end

  test "resolve! raises for invalid action" do
    elicitation = create_pending_elicitation

    error = assert_raises(ArgumentError) do
      elicitation.resolve!(action: "expired")
    end
    assert_match(/Invalid action/, error.message)
  end

  test "resolve! transitions from pending to cancel" do
    elicitation = create_pending_elicitation

    elicitation.resolve!(action: "cancel")

    assert_equal "cancel", elicitation.status
    assert_not_nil elicitation.responded_at
  end

  test "resolve! drops content sent with a cancel" do
    elicitation = create_pending_elicitation

    elicitation.resolve!(action: "cancel", content: { "confirmed" => true })

    assert_nil elicitation.response_content,
      "a cancel answers nothing — storing content would replay it to the MCP server as an answer"
  end

  test "to_poll_response for a cancelled elicitation reports the protocol's cancel action" do
    elicitation = create_pending_elicitation
    elicitation.resolve!(action: "cancel")

    response = elicitation.to_poll_response

    assert_equal "cancel", response[:action]
    assert_nil response[:content]
  end

  # === Expiry configuration ===

  test "default_expiration falls back to the built-in window when unconfigured" do
    with_expiration_env(nil) do
      assert_equal Elicitation::DEFAULT_EXPIRATION, Elicitation.default_expiration
    end
  end

  test "the built-in window is long enough to survive stepping away from the desk" do
    assert_operator Elicitation::DEFAULT_EXPIRATION, :>=, 30.minutes
  end

  test "default_expiration honors the operator's configured minutes" do
    with_expiration_env("90") do
      assert_equal 90.minutes, Elicitation.default_expiration
    end
  end

  test "default_expiration ignores a non-numeric configured value" do
    with_expiration_env("soon") do
      assert_equal Elicitation::DEFAULT_EXPIRATION, Elicitation.default_expiration
    end
  end

  test "default_expiration ignores a zero or negative configured value" do
    with_expiration_env("0") do
      assert_equal Elicitation::DEFAULT_EXPIRATION, Elicitation.default_expiration
    end

    with_expiration_env("-5") do
      assert_equal Elicitation::DEFAULT_EXPIRATION, Elicitation.default_expiration
    end
  end

  test "summary is bounded, so an unauthenticated create cannot copy a huge message onto a session" do
    elicitation = create_pending_elicitation
    elicitation.update!(message: "x" * 5_000)

    assert_operator elicitation.summary.length, :<=, Elicitation::SUMMARY_LIMIT
  end

  test "default_expiration clamps a configured value above the ceiling" do
    with_expiration_env((Elicitation::MAX_EXPIRATION.in_minutes.to_i + 1).to_s) do
      assert_equal Elicitation::MAX_EXPIRATION, Elicitation.default_expiration
    end
  end

  test "an elicitation created without an expiry gets the configured default" do
    with_expiration_env("120") do
      elicitation = Elicitation.create!(
        session: @session,
        request_id: "req-#{SecureRandom.hex(8)}",
        mode: "form",
        message: "Confirm action",
        requested_schema: {}
      )

      assert_in_delta 120.minutes.from_now, elicitation.expires_at, 5.seconds
    end
  end

  test "an explicit expiry is never overwritten by the default" do
    deadline = 3.minutes.from_now

    with_expiration_env("120") do
      elicitation = Elicitation.create!(
        session: @session,
        request_id: "req-#{SecureRandom.hex(8)}",
        mode: "form",
        message: "Confirm action",
        requested_schema: {},
        expires_at: deadline
      )

      assert_in_delta deadline, elicitation.expires_at, 1.second
    end
  end

  # === expire_if_needed! ===

  test "expire_if_needed! expires a pending elicitation past its expiration" do
    elicitation = create_expired_elicitation

    elicitation.expire_if_needed!

    assert_equal "expired", elicitation.status
    assert_not_nil elicitation.responded_at
  end

  test "expire_if_needed! does nothing for non-expired pending elicitation" do
    elicitation = create_pending_elicitation

    elicitation.expire_if_needed!

    assert_equal "pending", elicitation.status
    assert_nil elicitation.responded_at
  end

  test "expire_if_needed! does nothing for already resolved elicitation" do
    elicitation = create_resolved_elicitation
    original_status = elicitation.status

    elicitation.expire_if_needed!

    assert_equal original_status, elicitation.status
  end

  # === to_poll_response ===

  test "to_poll_response for pending elicitation" do
    elicitation = create_pending_elicitation
    response = elicitation.to_poll_response

    assert_equal "pending", response[:action]
    assert_nil response[:content]
    assert_equal elicitation.request_id, response[:_meta]["com.pulsemcp/request-id"]
    assert_not response[:_meta].key?("com.pulsemcp/responded-at")
  end

  test "to_poll_response for accepted elicitation" do
    elicitation = create_resolved_elicitation
    response = elicitation.to_poll_response

    assert_equal "accept", response[:action]
    assert_equal({ "approved" => true }, response[:content])
    assert_equal elicitation.request_id, response[:_meta]["com.pulsemcp/request-id"]
    assert response[:_meta].key?("com.pulsemcp/responded-at")
  end

  test "to_poll_response for declined elicitation" do
    elicitation = create_pending_elicitation
    elicitation.resolve!(action: "decline")
    response = elicitation.to_poll_response

    assert_equal "decline", response[:action]
  end

  # === Session blocking sync ===

  test "creating a pending elicitation flips a running session to needs_input" do
    assert_equal "running", @session.status

    create_pending_elicitation

    assert_equal "needs_input", @session.reload.status
    assert @session.blocked_on_elicitation?
  end

  test "blocking on an elicitation does NOT tear down the live agent process" do
    @session.update!(running_job_id: "job-abc-123")

    create_pending_elicitation

    @session.reload
    assert_equal "needs_input", @session.status
    assert_equal "job-abc-123", @session.running_job_id,
      "running_job_id must be preserved — the agent process is still alive awaiting the elicitation response"
  end

  test "resolving the last pending elicitation flips the session back to running" do
    elicitation = create_pending_elicitation
    assert_equal "needs_input", @session.reload.status

    elicitation.resolve!(action: "accept", content: { "confirmed" => true })

    assert_equal "running", @session.reload.status
    assert_not @session.blocked_on_elicitation?
  end

  test "declining the last pending elicitation flips the session back to running" do
    elicitation = create_pending_elicitation
    assert_equal "needs_input", @session.reload.status

    elicitation.resolve!(action: "decline")

    assert_equal "running", @session.reload.status
  end

  test "expiring the last pending elicitation flips the session back to running" do
    elicitation = create_pending_elicitation
    assert_equal "needs_input", @session.reload.status

    # Travel past the helper's 1-hour expiry so expire_if_needed! actually expires it.
    travel_to 2.hours.from_now do
      elicitation.expire_if_needed!
    end

    assert_equal "running", @session.reload.status
  end

  # === Surfacing a round-trip that ended without an answer ===

  test "expiring an elicitation records why the session's approval request went unanswered" do
    elicitation = create_pending_elicitation
    assert_equal "needs_input", @session.reload.status

    travel_to 2.hours.from_now do
      elicitation.expire_if_needed!
    end

    lost = @session.reload.lost_elicitation
    assert @session.lost_elicitation?
    assert_equal "expired", lost["reason"]
    assert_equal elicitation.request_id, lost["request_id"]
    assert_match(/send_email/, lost["summary"])
  end

  test "an answered elicitation leaves no lost marker behind" do
    elicitation = create_pending_elicitation

    elicitation.resolve!(action: "accept", content: { "confirmed" => true })

    assert_not @session.reload.lost_elicitation?
  end

  test "a dismissed (cancelled) elicitation is a real answer, not a lost round-trip" do
    elicitation = create_pending_elicitation

    elicitation.resolve!(action: "cancel")

    @session.reload
    assert_equal "running", @session.status
    assert_not @session.lost_elicitation?
  end

  test "expiring one of two concurrent elicitations does not claim the round-trip ended" do
    first = create_pending_elicitation
    # Outlives the travel below, so it is still active when the first expires —
    # otherwise both fall past their deadline and the session legitimately unblocks.
    create_pending_elicitation.update!(expires_at: 6.days.from_now)
    assert_equal "needs_input", @session.reload.status

    travel_to 2.hours.from_now do
      first.expire_if_needed!
    end

    @session.reload
    assert_equal "needs_input", @session.status, "still blocked on the second request"
    assert_not @session.lost_elicitation?,
      "the agent is still waiting on another approval — saying it continued without one would be false"
  end

  test "an expiry on an archived session raises no banner for a reader who is gone" do
    elicitation = create_pending_elicitation
    @session.reload.update_column(:status, "archived")

    travel_to 2.hours.from_now do
      elicitation.expire_if_needed!
    end

    assert_not @session.reload.lost_elicitation?
  end

  test "a fresh elicitation clears the lost marker of a session paused for a normal turn" do
    expiring = create_pending_elicitation
    travel_to 2.hours.from_now do
      expiring.expire_if_needed!
    end
    # The agent finished its turn after the expiry, so the session is back in
    # needs_input by a normal pause — a state block_on_elicitation cannot fire from.
    @session.reload.pause!
    assert @session.reload.lost_elicitation?

    create_pending_elicitation

    assert_not @session.reload.lost_elicitation?,
      "a live approval request must never render under a banner saying the last one was lost"
  end

  test "answering an elicitation clears a lost marker left by an earlier one" do
    elicitation = create_pending_elicitation
    # A banner left over from an earlier request, still on screen when this one
    # gets answered. The unblock is what has to clear it.
    @session.reload.record_lost_elicitation!(reason: "expired")

    elicitation.resolve!(action: "accept", content: { "confirmed" => true })

    @session.reload
    assert_equal "running", @session.status
    assert_not @session.lost_elicitation?
  end

  test "a fresh elicitation clears the previous one's lost marker" do
    expiring = create_pending_elicitation
    travel_to 2.hours.from_now do
      expiring.expire_if_needed!
    end
    assert @session.reload.lost_elicitation?

    create_pending_elicitation

    assert_not @session.reload.lost_elicitation?,
      "a live approval request supersedes whatever the previous one died of"
  end

  test "session stays needs_input while any pending elicitation remains" do
    first = create_pending_elicitation
    second = create_pending_elicitation
    assert_equal "needs_input", @session.reload.status

    first.resolve!(action: "accept")
    assert_equal "needs_input", @session.reload.status,
      "still blocked: a second elicitation is pending"

    second.resolve!(action: "decline")
    assert_equal "running", @session.reload.status,
      "unblocked: no pending elicitation remains"
  end

  test "does not flip a session that is not running" do
    @session.pause!
    assert_equal "needs_input", @session.status
    assert_not @session.blocked_on_elicitation?

    create_pending_elicitation

    @session.reload
    assert_equal "needs_input", @session.status
    assert_not @session.blocked_on_elicitation?,
      "a normal turn-completion pause must not be re-labelled as an elicitation block"
  end

  test "resolving an elicitation does not flip a normally-paused session to running" do
    # Session paused for a normal turn completion, then an elicitation is resolved.
    # The unblock guard (blocked_on_elicitation?) must prevent a spurious resume.
    elicitation = create_pending_elicitation
    assert_equal "needs_input", @session.reload.status

    # Simulate the marker being absent (normal pause) by clearing it.
    @session.update_column(:metadata, (@session.metadata || {}).except("blocked_on_elicitation"))

    elicitation.resolve!(action: "accept")

    assert_equal "needs_input", @session.reload.status,
      "without the marker, resolution must not force the session to running"
  end

  # === Association ===

  test "belongs to session" do
    elicitation = create_pending_elicitation
    assert_instance_of Session, elicitation.session
  end

  test "session has_many elicitations" do
    assert @session.respond_to?(:elicitations)
    assert_kind_of ActiveRecord::Associations::CollectionProxy, @session.elicitations
  end

  test "destroying session destroys elicitations" do
    create_pending_elicitation
    elicitation_ids = @session.elicitation_ids

    assert elicitation_ids.any?, "Test setup: session should have elicitations"

    @session.destroy!

    elicitation_ids.each do |id|
      assert_nil Elicitation.find_by(id: id), "Elicitation #{id} should be destroyed"
    end
  end

  # === Telling the human ===
  #
  # Session #27239: a 1Password write waited on Tadas's approval three times and
  # he never knew. Whatever path creates an elicitation, a person is now being
  # asked something, so each one must produce a Notification row and a push.

  test "creating an elicitation enqueues its own elicitation_pending push, keyed by its id" do
    elicitation = nil
    assert_enqueued_jobs 1, only: SendPushNotificationJob do
      elicitation = create_pending_elicitation
    end

    assert_enqueued_with(
      job: SendPushNotificationJob,
      args: [ @session.id, :elicitation_pending, "Confirm sending email to user@example.com", elicitation.id ]
    )
  end

  test "two prompts on one session minutes apart each get a notification row and a push" do
    WebPushService.any_instance.expects(:send_to_all).twice.returns({ sent: 1, failed: 0, expired: 0 })

    first = second = nil
    perform_enqueued_jobs(only: SendPushNotificationJob) do
      first = create_pending_elicitation
      first.resolve!(action: "decline")
      travel 2.minutes
      second = create_pending_elicitation
    end

    rows = @session.notifications.where(notification_type: "elicitation_pending")
    assert_equal [ first.id, second.id ].sort, rows.pluck(:transition_marker).sort,
      "the retry after a decline is a new question; the 15-minute dedup for unmarked types must not swallow it"
  end

  test "a retried push job for the same elicitation does not add a second row" do
    WebPushService.any_instance.expects(:send_to_all).once.returns({ sent: 1, failed: 0, expired: 0 })
    elicitation = create_pending_elicitation

    assert_difference -> { @session.notifications.count }, 1 do
      2.times { SendPushNotificationJob.perform_now(@session.id, :elicitation_pending, elicitation.message, elicitation.id) }
    end
  end

  test "a prompt answered before its push job runs gets no row and no push" do
    WebPushService.any_instance.expects(:send_to_all).never
    elicitation = create_pending_elicitation
    elicitation.resolve!(action: "accept", content: { "confirmed" => true })

    assert_no_difference -> { @session.notifications.count } do
      perform_enqueued_jobs(only: SendPushNotificationJob)
    end
  end

  test "a failed push enqueue does not fail the elicitation's creation" do
    SendPushNotificationJob.stubs(:perform_later).raises(StandardError, "queue down")

    assert_difference -> { Elicitation.count }, 1 do
      create_pending_elicitation
    end
  end

  # === A session's own request for help ===

  test "a session's own request has no deadline, is never active, and is awaiting an answer" do
    help = create_help_request

    assert_nil help.expires_at
    assert_predicate help, :raised_by_session?
    assert_not_includes Elicitation.active, help
    assert_not_includes Elicitation.expired_pending, help
    assert_includes Elicitation.open_requests, help
    assert_includes Elicitation.awaiting_answer, help
    help.expire_if_needed!
    assert_predicate help.reload, :pending?
  end

  test "awaiting_answer also holds an MCP server's live request, and drops answered ones" do
    live = Elicitation.create!(session: @session, request_id: "req-#{SecureRandom.hex(4)}", mode: "form", message: "Send?", requested_schema: {})
    help = create_help_request
    assert_equal [ live.id, help.id ].sort, @session.elicitations.awaiting_answer.ids.sort

    help.resolve!(action: "decline")
    assert_equal [ live.id ], @session.elicitations.awaiting_answer.ids
  end

  test "a session's own request does not block its session" do
    session = sessions(:running)
    create_help_request(session)

    assert_equal "running", session.reload.status
    assert_not session.blocked_on_elicitation?
  end

  test "an unknown kind or answerer is refused" do
    assert_not Elicitation.new(session: @session, request_id: "x", mode: "form", message: "m", kind: "merge").valid?
    assert_not Elicitation.new(session: @session, request_id: "y", mode: "form", message: "m", answerer: "robot").valid?
  end

  test "archiving a session withdraws its open requests for help and leaves an MCP server's alone" do
    session = sessions(:needs_input)
    help = create_help_request(session)
    server = Elicitation.create!(session: session, request_id: "req-#{SecureRandom.hex(4)}", mode: "form", message: "Send?", requested_schema: {})

    session.archive!

    help.reload
    assert_equal "cancel", help.status
    assert_predicate help, :withdrawn?
    assert_equal "pending", server.reload.status
  end

  test "an answer to a session's own request drops empty fields, and must fill the required ones" do
    help = create_help_request
    assert_raises(Elicitation::IncompleteAnswer) { help.resolve!(action: "accept", content: { "answer" => "" }) }
    assert_predicate help.reload, :pending?

    help.resolve!(action: "accept", content: { "answer" => "staging", "note" => nil })
    assert_equal({ "answer" => "staging" }, help.reload.response_content)
  end

  test "a decline of a session's own request needs no fields, and an MCP server's accept is not held to its form" do
    create_help_request.resolve!(action: "decline")

    server = Elicitation.create!(
      session: @session, request_id: "req-#{SecureRandom.hex(4)}", mode: "form", message: "Send?",
      requested_schema: { "type" => "object", "properties" => { "confirm" => { "type" => "boolean" } }, "required" => [ "confirm" ] }
    )
    server.resolve!(action: "accept", content: { "confirm" => nil })
    assert_equal({ "confirm" => nil }, server.reload.response_content)
  end

  test "asking_line names who asked and the request" do
    help = create_help_request
    assert_includes help.asking_line, "the session asked for help, request `#{help.request_id}`: Which database?"
  end

  private

  def create_help_request(session = @session)
    Elicitation.create!(
      session: session,
      request_id: "help-#{SecureRandom.uuid}",
      kind: "help",
      mode: "form",
      message: "Which database?",
      requested_schema: Mcp::Tools::RequestHelp::DEFAULT_SCHEMA
    )
  end

  def create_pending_elicitation
    Elicitation.create!(
      session: @session,
      request_id: "req-#{SecureRandom.hex(8)}",
      mode: "form",
      message: "Confirm sending email to user@example.com",
      requested_schema: { "type" => "object", "properties" => { "confirmed" => { "type" => "boolean" } } },
      meta: { "com.pulsemcp/request-id" => "test", "com.pulsemcp/tool-name" => "send_email" },
      tool_name: "send_email",
      expires_at: 1.hour.from_now
    )
  end

  def create_expired_elicitation
    Elicitation.create!(
      session: @session,
      request_id: "req-expired-#{SecureRandom.hex(8)}",
      mode: "form",
      message: "This elicitation has expired",
      requested_schema: { "type" => "object" },
      meta: {},
      expires_at: 1.hour.ago
    )
  end

  def create_resolved_elicitation
    Elicitation.create!(
      session: @session,
      request_id: "req-resolved-#{SecureRandom.hex(8)}",
      mode: "form",
      message: "Approve deployment to staging",
      requested_schema: { "type" => "object" },
      meta: {},
      tool_name: "deploy",
      status: "accept",
      response_content: { "approved" => true },
      responded_at: 5.minutes.ago,
      expires_at: 1.hour.from_now
    )
  end
end
