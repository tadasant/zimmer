# frozen_string_literal: true

require "test_helper"

# The staleness arithmetic behind the Status panel's "N messages since summary
# generated" line and behind the refusal to regenerate a current summary.
class SessionStatusSummaryTest < ActiveSupport::TestCase
  setup do
    @session = Session.create!(
      prompt: "work",
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "main"
    )
  end

  def summary(**attrs)
    SessionStatusSummary.create!({ session: @session, state: "ready" }.merge(attrs))
  end

  test "messages_since is the difference between the live count and the count at generation" do
    record = summary(summary: "All good.", transcript_line_count: 40)

    assert_equal 0, record.messages_since(40)
    assert_equal 7, record.messages_since(47)
  end

  test "messages_since never goes negative when a transcript shrinks" do
    record = summary(summary: "All good.", transcript_line_count: 40)

    assert_equal 0, record.messages_since(12)
  end

  test "a summary of an unchanged session is not stale" do
    record = summary(summary: "All good.", transcript_line_count: 40)

    assert_not record.stale?(40)
  end

  test "one new transcript line makes a summary stale" do
    record = summary(summary: "All good.", transcript_line_count: 40)

    assert record.stale?(41)
  end

  test "a record with no summary text is always stale" do
    record = summary(summary: nil, state: "idle", transcript_line_count: 40)

    assert record.stale?(40)
  end

  test "a generation started just now is pending" do
    record = summary(state: "pending", requested_at: 1.minute.ago)

    assert record.pending?
    assert_not record.abandoned?
  end

  test "a generation that outlived the timeout is abandoned, not pending" do
    record = summary(state: "pending", requested_at: (SessionStatusSummary::PENDING_TIMEOUT + 1.minute).ago)

    assert_not record.pending?
    assert record.abandoned?
  end

  # The generating fork writes absolute URLs (it cannot know where its answer
  # renders), but a link to this session's own transcript is a fragment on the
  # page the reader is already on.
  test "a link to this session's own transcript collapses to a bare fragment" do
    record = summary(summary: "CI went red — [see here](https://zimmer.example.com/sessions/#{@session.id}#message-6).")

    assert_equal "CI went red — [see here](#message-6).", record.summary_markdown
  end

  test "the host is not matched, so a summary written under a stale base URL still collapses" do
    record = summary(summary: "[here](http://localhost:3000/sessions/#{@session.id}#message-12)")

    assert_equal "[here](#message-12)", record.summary_markdown
  end

  test "a link to a different session is left absolute" do
    other = @session.id + 1
    text = "[that session](https://zimmer.example.com/sessions/#{other}#message-6)"

    assert_equal text, summary(summary: text).summary_markdown
  end

  test "an external link is left alone" do
    text = "[PR #301](https://github.com/tadasant/zimmer/pull/301)"

    assert_equal text, summary(summary: text).summary_markdown
  end

  test "state must be one of the known states" do
    record = SessionStatusSummary.new(session: @session, state: "whatever")

    assert_not record.valid?
    assert_includes record.errors[:state], "is not included in the list"
  end

  # ---- Archived sessions a summary names -------------------------------------

  def other_session(**attrs)
    Session.create!({ prompt: "p", agent_runtime: "claude_code", git_root: "https://github.com/test/repo.git" }.merge(attrs))
  end

  test "mentioned_session_ids reads links and session numbers, and leaves out the summary's own session" do
    record = summary(summary: "Trash [session #12](https://z.example/sessions/12), see Session #34, ignore 2 sessions " \
                              "5 days old, and [this](https://z.example/sessions/#{@session.id}#message-3).")

    assert_equal [ 12, 34 ], record.mentioned_session_ids
  end

  # Not only the ones archived after it was written: the fork that regenerates
  # a summary knows only its own conversation, and can repeat the stale advice.
  test "archived_mentions names every archived session the summary names, and nothing else" do
    archived_after = other_session(status: :archived, archived_at: 1.hour.ago)
    archived_before = other_session(status: :archived, archived_at: 3.hours.ago)
    still_open = other_session(status: :needs_input)
    record = summary(generated_at: 2.hours.ago,
                     summary: "Trash session ##{archived_after.id}. Session ##{archived_before.id} finished. " \
                              "Answer session ##{still_open.id}.")

    result = SessionStatusSummary.archived_mentions([ record, nil ])

    assert_equal [ archived_after.id, archived_before.id ], result.fetch(record.id)
  end

  test "archived_mentions is empty when nothing named is archived" do
    record = summary(summary: "Nothing needed.", generated_at: 1.hour.ago)

    assert_equal({}, SessionStatusSummary.archived_mentions([ record ]))
  end

  # A parent's "child #X finished; merge its PR" still stands after #X archives
  # itself, so the line settles only an archive or a trash.
  test "archived_mentions_line settles an archive or trash and leaves anything else standing" do
    one = SessionStatusSummary.archived_mentions_line([ 25_061 ])
    two = SessionStatusSummary.archived_mentions_line([ 1, 2 ])

    assert_equal "Session #25061, named in this summary, is archived now. If the summary asks to archive or trash it, " \
                 "that is already done: do not raise it as pending or try again. Anything else it asks still stands.", one
    assert_match(/\ASessions #1 and #2, named in this summary, are archived now\. If the summary asks to archive or trash them/, two)
    assert_nil SessionStatusSummary.archived_mentions_line([])
  end
end
