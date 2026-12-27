# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"

# `get_user_view` — the dashboard's Your board over MCP: the same grouping and
# order the human sees (Sessions::BoardV2), and the facts a decision on each row
# turns on.
class Mcp::Tools::UserViewToolsTest < ActiveSupport::TestCase
  GREEN_PR = "https://github.com/o/r/pull/42"

  setup do
    Session.any_instance.stubs(:broadcast_status_change)
    Session.any_instance.stubs(:broadcast_update_to_sessions_index)
    Session.any_instance.stubs(:broadcast_create_to_sessions_index)
    Session.delete_all

    @read = Mcp::Tools::GetUserView.new(context: Mcp::Context.new(tool_groups: "sessions"))
  end

  def make_session(status: :needs_input, klass: SessionGenesis::SPOT, precedence: 0, title: "A session", custom_metadata: {})
    Session.create!(
      git_root: "https://github.com/test/repo.git", prompt: "p", title: title,
      status: status, scheduling_class: klass, precedence: precedence,
      custom_metadata: custom_metadata
    )
  end

  # ---- The read --------------------------------------------------------------

  test "a row says what its session is waiting on an answer to" do
    session = make_session(title: "Import")
    help = Elicitation.create!(
      session: session, request_id: "help-#{SecureRandom.uuid}", kind: "help", mode: "form",
      message: "Skip the rows with no email?", requested_schema: {}
    )

    output = @read.call({})

    assert_includes output, "- **Waiting on an answer:** the session asked for help, request `#{help.request_id}`: Skip the rows with no email?"
  end

  test "an empty board says so rather than returning an empty list" do
    assert_includes @read.call({}), "the board is empty"
  end

  test "rows come back in the board's own order: Uncategorized, then each category, most recently changed first" do
    freeze_time do
      infra = BoardCategory.create!(name: "Infra")
      research = BoardCategory.create!(name: "Research")
      parked = BoardCategory.create!(name: "Parked", visibility: SessionVisibility::SNOOZED, snoozed_until: 2.days.from_now)

      touch = ->(session, ago) { session.update_columns(last_changed_at: ago.ago) }
      research_old = make_session(title: "research old", klass: SessionGenesis::PRIORITY, precedence: 100_000)
      research_old.update_columns(board_category_id: research.id)
      touch.call(research_old, 3.hours)
      research_new = make_session(title: "research new")
      research_new.update_columns(board_category_id: research.id)
      touch.call(research_new, 1.hour)
      # A person opened the older one a minute ago. That is not a change.
      research_old.update!(metadata: (research_old.metadata || {}).merge("last_user_activity_at" => 1.minute.ago.iso8601))
      infra_row = make_session(title: "infra row")
      infra_row.update_columns(board_category_id: infra.id)
      touch.call(infra_row, 5.hours)
      loose = make_session(title: "loose row")
      touch.call(loose, 9.hours)
      tucked = make_session(title: "tucked row")
      tucked.update_columns(board_category_id: parked.id)

      output = @read.call({})

      assert_includes output, "1. loose row (ID: #{loose.id})", "Uncategorized is drawn first, however long ago it changed"
      assert_includes output, "2. infra row (ID: #{infra_row.id})"
      assert_includes output, "3. research new (ID: #{research_new.id})", "inside a category, most recently changed first, however recently a person touched the other"
      assert_includes output, "4. research old (ID: #{research_old.id})", "precedence and class do not order the board"
      assert_includes output, "- **Category:** Uncategorized"
      assert_includes output, "- **Category:** Research"
      assert_not_includes output, "tucked row", "a snoozed category's rows are off the board"
      assert_includes output, "Not listed — in categories the person has taken off the board: Parked (snoozed until #{2.days.from_now.utc.iso8601}): 1."
      assert_includes output, "4 row(s)"
    end
  end

  test "a board whose every row is in a tucked-away category says where they are, not that it is empty" do
    parked = BoardCategory.create!(name: "Parked", visibility: SessionVisibility::BACKLOGGED)
    make_session(title: "parked row").update_columns(board_category_id: parked.id)

    output = @read.call({})

    assert_includes output, "Nothing is on the board."
    assert_includes output, "Parked (backlogged): 1"
    assert_not_includes output, "the board is empty"
  end

  test "a snoozed category with no end time is reported, not raised on" do
    parked = BoardCategory.create!(name: "Parked", visibility: SessionVisibility::SNOOZED, snoozed_until: 1.day.from_now)
    parked.update_columns(snoozed_until: nil)
    make_session(title: "parked row").update_columns(board_category_id: parked.id)

    assert_includes @read.call({}), "Parked (snoozed with no end time): 1"
  end

  test "a board the cap cut short says so" do
    row = make_session(title: "kept row")
    Sessions::BoardV2.stubs(:build).returns(
      Sessions::BoardV2::Result.new(uncategorized: [ row ], sections: [], tucked: [], truncated: true)
    )

    assert_includes @read.call({}), "1 row(s) — capped at #{Mcp::Tools::GetUserView::MAX_ROWS}"
  end

  # The three facts a decision on this board turns on that a plain session
  # listing does not carry.
  test "a row carries the agent root, the generated status and the PR with its CI verdict" do
    session = make_session(custom_metadata: {
      "github_pull_request_urls" => [ GREEN_PR ],
      "github_pull_request_statuses" => { GREEN_PR => "open" },
      "github_pull_request_ci_statuses" => { GREEN_PR => "pass" }
    })
    session.update!(metadata: (session.metadata || {}).merge("agent_root_key" => "zimmer"))
    SessionStatusSummary.create!(session: session, state: "ready",
      summary: "Holding the PR for a merge decision.", transcript_line_count: session.transcript_line_count)

    output = @read.call({})

    assert_includes output, "- **Agent root:** zimmer"
    assert_includes output, GREEN_PR
    assert_includes output, "CI pass"
    assert_includes output, "Holding the PR for a merge decision."
    assert_match(/\*\*Mergeable:\*\* yes/, output)
  end

  # A row the human has already actioned is not an outstanding decision, and a
  # reader that could not tell would keep presenting it as one.
  test "a row the human has already pressed Merge on says so" do
    session = make_session(status: :running, custom_metadata: {
      "github_pull_request_urls" => [ GREEN_PR ],
      "github_pull_request_statuses" => { GREEN_PR => "open" },
      "github_pull_request_ci_statuses" => { GREEN_PR => "pass" }
    })
    Sessions::AuthorizeMerge.call(session: session)

    output = @read.call("status" => [ "running" ])

    assert_match(/\*\*Merge already authorized\*\*/, output)
  end

  # There is no tool for PRESSING that button, and that is the design rather than
  # an omission: what sanctions an agent merging its own work is that a human
  # clicked it.
  #
  # The two merge_attestations tools are the one named exception: they receive
  # an approval another Zimmer signed from a person's confirmed yes, and the
  # authority is that signature, which no tool can produce
  # (test/services/merge_attestations/issuer_test.rb holds that line).
  RECEIVES_SIGNED_APPROVALS = %w[Mcp::Tools::GetMergeAttestationTarget Mcp::Tools::SubmitMergeAttestation].freeze

  test "no tool in any group can authorize a merge" do
    all = Mcp::Registry::ALL_TOOLS.map { |d| d.klass } - RECEIVES_SIGNED_APPROVALS

    assert_empty all.grep(/AuthorizeMerge|Merge/),
      "the Merge button must stay browser-only — an MCP tool for it would let an agent authorize its own merge"
  end

  test "a row whose PR is not green says why it is not mergeable" do
    make_session(custom_metadata: {
      "github_pull_request_urls" => [ GREEN_PR ],
      "github_pull_request_statuses" => { GREEN_PR => "open" },
      "github_pull_request_ci_statuses" => { GREEN_PR => "pending" }
    })

    assert_match(/\*\*Mergeable:\*\* no — CI is pending/, @read.call({}))
  end

  test "the default filter is the board's own: needs_input, on board" do
    parked = make_session(status: :needs_input, title: "parked")
    make_session(status: :running, title: "running")

    output = @read.call({})

    assert_includes output, "parked"
    assert_not_includes output, "(ID: #{Session.find_by(title: 'running').id})"
    assert_includes output, "1 row(s)"
    assert_includes output, "(ID: #{parked.id})"
  end

  # An ABSENT status filter takes the board's default; an explicitly EMPTY one is
  # "every status". Those are different requests, exactly as the dashboard's own
  # Filters form treats them.
  test "an explicitly empty status list widens to every status" do
    make_session(status: :needs_input, title: "parked")
    make_session(status: :running, title: "running one")

    output = @read.call("status" => [])

    assert_includes output, "parked"
    assert_includes output, "running one"
  end

  test "summary_chars 0 drops the blurb, which is how a large board is paged cheaply" do
    session = make_session
    SessionStatusSummary.create!(session: session, state: "ready", summary: "A long blurb.",
      transcript_line_count: session.transcript_line_count)

    assert_not_includes @read.call("summary_chars" => 0), "A long blurb."
    assert_includes @read.call({}), "A long blurb."
  end

  test "pagination reports how far through the board a page is" do
    3.times { |i| make_session(precedence: 10 - i, title: "row #{i}") }

    first = @read.call("per_page" => 2)

    assert_includes first, "page 1 of 2"
    assert_includes first, "Use page=2"
    assert_includes @read.call("per_page" => 2, "page" => 2), "page 2 of 2"
  end

  # ---- Registration ----------------------------------------------------------

  test "the read is in the sessions group and its readonly variant" do
    assert_includes Mcp::Registry.tools_for(%w[sessions]).map(&:tool_name), "get_user_view"
    assert_includes Mcp::Registry.tools_for(%w[sessions_readonly]).map(&:tool_name), "get_user_view"
  end

  # ---- CarPlay fit ----------------------------------------------------------

  test "every row carries its CarPlay fit, and the filter drops laptop-only rows without reordering" do
    laptop = make_session(klass: SessionGenesis::PRIORITY, precedence: 50, title: "needs the mac")
    laptop.update!(carplay_fit: "laptop_only", carplay_fit_reason: "credential", carplay_fit_source: "auto", carplay_fit_line_count: 0)
    ok = make_session(klass: SessionGenesis::PRIORITY, precedence: 10, title: "say yes")
    ok.update!(carplay_fit: "carplay_ok", carplay_fit_reason: "decision", carplay_fit_source: "auto", carplay_fit_line_count: 0)
    untagged = make_session(klass: SessionGenesis::PRIORITY, precedence: 5, title: "nobody judged")

    board = @read.call({})
    assert_includes board, "3. needs the mac (ID: #{laptop.id})"
    assert_includes board, "- **CarPlay fit:** Laptop only (a credential) · auto · current"
    assert_includes board, "- **CarPlay fit:** untagged"

    driving = @read.call({ "carplay_fit" => "not_laptop_only" })
    assert_not_includes driving, "needs the mac"
    assert_includes driving, "1. nobody judged (ID: #{untagged.id})"
    assert_includes driving, "2. say yes (ID: #{ok.id})"
  end

  # A filtered read must not pass for the whole board: the dropped rows are
  # counted AND described, for every caller, not just Live Mode.
  test "the carplay_fit filter says how many rows it dropped and what kind they were" do
    2.times { |i| make_session(title: "cred #{i}").update!(carplay_fit: "laptop_only", carplay_fit_reason: "credential", carplay_fit_source: "auto", carplay_fit_line_count: 0) }
    make_session(title: "console").update!(carplay_fit: "laptop_only", carplay_fit_reason: "manual_steps", carplay_fit_source: "auto", carplay_fit_line_count: 0)
    make_session(title: "no reason").update!(carplay_fit: "laptop_only", carplay_fit_source: "auto", carplay_fit_line_count: 0)
    make_session(title: "say yes").update!(carplay_fit: "carplay_ok", carplay_fit_reason: "decision", carplay_fit_source: "auto", carplay_fit_line_count: 0)
    make_session(title: "nobody judged")

    driving = @read.call({ "carplay_fit" => "not_laptop_only" })
    assert_includes driving, "The carplay_fit filter (not_laptop_only) left out 4 row(s) that match the other filters: " \
                             "4 laptop-only (2 a credential, 1 manual steps, 1 no reason given). This is not the whole board"

    ok_only = @read.call({ "carplay_fit" => "carplay_ok" })
    assert_includes ok_only, "left out 5 row(s) that match the other filters: 4 laptop-only (2 a credential, 1 manual steps, 1 no reason given), 1 untagged."
  end

  test "a filter that drops every row says so, and never that the board is empty" do
    make_session(title: "needs the mac").update!(carplay_fit: "laptop_only", carplay_fit_reason: "credential", carplay_fit_source: "auto", carplay_fit_line_count: 0)

    output = @read.call({ "carplay_fit" => "not_laptop_only" })

    assert_not_includes output, "the board is empty"
    assert_includes output, "No row passes the carplay_fit filter, but the board is NOT empty."
    assert_includes output, "left out 1 row(s) that match the other filters: 1 laptop-only (1 a credential)"
  end

  test "an empty board under a carplay_fit filter is still called empty" do
    assert_includes @read.call({ "carplay_fit" => "not_laptop_only" }), "the board is empty"
  end

  test "a filter that dropped nothing says that too" do
    make_session(title: "say yes")

    assert_includes @read.call({ "carplay_fit" => "not_laptop_only" }), "The carplay_fit filter (not_laptop_only) left out no rows"
  end

  # ---- Last touched ----------------------------------------------------------

  # The Live Mode default: what the person was last on, minus what needs a screen.
  # A priority session high on the board does not outrank a spot one the person
  # touched more recently, and a laptop-only row is dropped however recent.
  test "order last_touched with the CarPlay filter puts the most recently touched first and drops laptop-only rows" do
    freeze_time do
      board_top = make_session(klass: SessionGenesis::PRIORITY, precedence: 100_000, title: "board top")
      board_top.update_columns(created_at: 3.days.ago)
      board_top.update!(metadata: (board_top.metadata || {}).merge("last_user_activity_at" => 2.days.ago.iso8601))

      recent = make_session(klass: SessionGenesis::SPOT, precedence: 0, title: "touched an hour ago")
      recent.update_columns(created_at: 5.days.ago)
      recent.update!(metadata: (recent.metadata || {}).merge("last_user_activity_at" => 1.hour.ago.iso8601))

      never = make_session(klass: SessionGenesis::SPOT, precedence: 0, title: "never touched")
      never.update_columns(created_at: 1.day.ago)

      laptop = make_session(klass: SessionGenesis::SPOT, precedence: 0, title: "needs the mac")
      laptop.update!(metadata: (laptop.metadata || {}).merge("last_user_activity_at" => 1.minute.ago.iso8601),
        carplay_fit: "laptop_only", carplay_fit_reason: "credential", carplay_fit_source: "auto", carplay_fit_line_count: 0)

      board = @read.call({})
      assert_includes board, "Ordered top to bottom exactly as the human sees it", "the default order is still the board's"

      output = @read.call({ "order" => "last_touched", "carplay_fit" => "not_laptop_only" })

      assert_includes output, "Ordered by last touched, most recent first"
      assert_not_includes output, "needs the mac"
      assert_includes output, "The carplay_fit filter (not_laptop_only) left out 1 row(s)"
      assert_includes output, "1. touched an hour ago (ID: #{recent.id})"
      assert_includes output, "2. never touched (ID: #{never.id})"
      assert_includes output, "3. board top (ID: #{board_top.id})"
      assert_includes output, "- **Last touched:** #{1.hour.ago.utc.iso8601} (about 1 hour ago)"
      assert_includes output, "- **Last touched:** #{1.day.ago.utc.iso8601} (1 day ago) (never touched — this is when it was created)"
      assert_includes output, "This is not the board's order",
        "a last-touched list must not be written back as the board's order"
    end
  end

  test "order last_changed is one flat list by the last automated change, not by a person's touch" do
    freeze_time do
      infra = BoardCategory.create!(name: "Infra")
      agent_replied = make_session(title: "agent replied")
      agent_replied.update_columns(board_category_id: infra.id, last_changed_at: 10.minutes.ago)
      person_opened = make_session(title: "person opened")
      person_opened.update_columns(last_changed_at: 2.hours.ago)
      person_opened.update!(metadata: { "last_user_activity_at" => 1.minute.ago.iso8601 })

      output = @read.call({ "order" => "last_changed" })

      assert_includes output, "Ordered by last changed, most recent first"
      assert_includes output, "1. agent replied (ID: #{agent_replied.id})", "a category does not group a flat list"
      assert_includes output, "2. person opened (ID: #{person_opened.id})"
      assert_includes output, "- **Last changed:** #{10.minutes.ago.utc.iso8601} (10 minutes ago)"
      assert_includes output, "This is not the board's order"
    end
  end

  test "an unknown order falls back to the board's order" do
    make_session(title: "older")
    newer = make_session(title: "newer")

    output = @read.call({ "order" => "sideways" })

    assert_includes output, "1. newer (ID: #{newer.id})"
    assert_includes output, "Ordered top to bottom exactly as the human sees it"
  end

  # Same filters, different order: last_touched honours status and visibility,
  # pages, and the hidden count prints in board order too.
  test "order last_touched keeps the filters and pages, and the carplay count shows in board order too" do
    freeze_time do
      older = make_session(title: "older")
      older.update!(metadata: (older.metadata || {}).merge("last_user_activity_at" => 2.hours.ago.iso8601))
      newer = make_session(title: "newer")
      newer.update!(metadata: (newer.metadata || {}).merge("last_user_activity_at" => 1.hour.ago.iso8601))
      make_session(status: :running, title: "running one")
      snoozed = make_session(title: "snoozed one")
      snoozed.update!(metadata: (snoozed.metadata || {}).merge("last_user_activity_at" => 1.minute.ago.iso8601))
      snoozed.update_columns(visibility: SessionVisibility::HIDDEN)
      laptop = make_session(title: "needs the mac")
      laptop.update!(carplay_fit: "laptop_only", carplay_fit_reason: "credential", carplay_fit_source: "auto", carplay_fit_line_count: 0)

      first = @read.call({ "order" => "last_touched", "per_page" => 1, "visibility" => "on_board", "carplay_fit" => "not_laptop_only" })
      assert_not_includes first, "running one"
      assert_includes first, "1. newer (ID: #{newer.id})", "the hidden row touched a minute ago is off the board"
      assert_includes first, "page 1 of"
      assert_includes first, "*More rows. Use page=2.*"

      all_rows = @read.call({ "order" => "last_touched", "status" => [ "needs_input" ] })
      assert_not_includes all_rows, "running one"
      assert_not_includes all_rows, "snoozed one"
      assert_operator all_rows.index("newer"), :<, all_rows.index("older")

      board = @read.call({ "carplay_fit" => "not_laptop_only" })
      assert_includes board, "The carplay_fit filter (not_laptop_only) left out 1 row(s)"
      assert_includes board, "That is the whole board."
    end
  end

  # ---- Finished hand-backs (live conversation 48) ------------------------------

  def summarize(session, text, at:)
    SessionStatusSummary.create!(session: session, state: "ready", summary: text,
                                 generated_at: at, transcript_line_count: session.transcript_line_count)
  end

  def human_said(session, at:)
    HumanMessage.create!(session: session, author: "tadasant", channel: HumanMessage::LIVE_MODE,
                         content: "Yes", occurred_at: at)
  end

  test "a row whose status sends the person to a session they have answered since says so" do
    freeze_time do
      worker = make_session(status: :waiting, title: "worker")
      router = make_session(title: "router")
      summarize(router, "Read the plan, then reply in [session ##{worker.id}](https://zimmer.example.com/sessions/#{worker.id}) " \
                        "to approve the next step.", at: 10.hours.ago)
      human_said(worker, at: 10.minutes.ago)

      output = @read.call({})

      assert_includes output, "- **Answered elsewhere since this status was written:** it sends the person to " \
                              "##{worker.id} (at #{10.minutes.ago.utc.iso8601}), and they have spoken there since."
      assert_includes output, "Not every row here is a request: 1 of the rows on this page is a finished hand-back (" \
                              "1 sends the person to a session they have spoken in since the status was written"
      assert_includes output, "- **Generated status** (current)", "the row's own summary is still current; that is the trap"
    end
  end

  test "a named session nobody has spoken in since, or one answered before the summary, is not reported" do
    freeze_time do
      quiet = make_session(status: :waiting, title: "quiet")
      answered_before = make_session(status: :waiting, title: "answered before")
      human_said(answered_before, at: 11.hours.ago)
      router = make_session(title: "router")
      summarize(router, "See [#2](https://z.example/sessions/#{quiet.id}) and session ##{answered_before.id}.",
                at: 10.hours.ago)

      output = @read.call({})

      assert_not_includes output, "Answered elsewhere since", "no named session has news since the summary"
      assert_not_includes output, "Not every row here is a request"
    end
  end

  test "a row linking only itself, or with no summary, carries no answered-elsewhere line" do
    plain = make_session(title: "plain")
    selfish = make_session(title: "self")
    summarize(selfish, "See [this](https://z.example/sessions/#{selfish.id}).", at: 1.hour.ago)
    human_said(selfish, at: 1.minute.ago)

    output = @read.call({})

    assert_includes output, "(ID: #{plain.id})"
    assert_not_includes output, "Answered elsewhere since"
    assert_not_includes output, "Not every row here is a request"
  end

  test "a row whose own current read is nothing_needed is marked a hand-back, and a stale one is not" do
    done = make_session(title: "answered router")
    done.update!(carplay_fit: "carplay_ok", carplay_fit_reason: "nothing_needed", carplay_fit_source: "auto", carplay_fit_line_count: 0)
    moved = make_session(title: "moved since")
    moved.update!(carplay_fit: "carplay_ok", carplay_fit_reason: "nothing_needed", carplay_fit_source: "auto", carplay_fit_line_count: 0)
    # The session wrote past its mark, so the mark is about an earlier state.
    moved.update!(transcript: Array.new(5) { |i| { "type" => "user", "message" => { "content" => "line #{i}" } } })
    asking = make_session(title: "asks a decision")
    asking.update!(carplay_fit: "carplay_ok", carplay_fit_reason: "decision", carplay_fit_source: "auto", carplay_fit_line_count: 0)

    output = @read.call({ "order" => "last_touched" })
    rows = output.split(/^### /).drop(1).index_by { |row| row[/\(ID: (\d+)\)/, 1].to_i }

    assert_includes rows[done.id], "- **Needs from the person:** nothing"
    assert_not_includes rows[moved.id], "Needs from the person", "a stale mark is about an earlier state"
    assert_not_includes rows[asking.id], "Needs from the person"
    assert_includes output, "Not every row here is a request: 1 of the rows on this page is a finished hand-back (1 says nothing is needed from the person;"
  end

  test "Live Mode's get_user_view carries the same hand-back lines" do
    freeze_time do
      worker = make_session(status: :waiting, title: "events worker")
      router = make_session(title: "events router")
      router.update!(carplay_fit: "carplay_ok", carplay_fit_reason: "nothing_needed", carplay_fit_source: "auto", carplay_fit_line_count: 0)
      summarize(router, "Answer the five questions in [session](https://z.example/sessions/#{worker.id}).", at: 8.hours.ago)
      human_said(worker, at: 20.minutes.ago)

      live = Mcp::Tools::LiveModeGetUserView.new(context: Mcp::Context.new(tool_groups: "live_mode"))
      output = live.call({ "carplay_fit" => "not_laptop_only" })

      assert_includes output, "1 of the rows on this page is a finished hand-back (1 says nothing is needed from the person; " \
                              "1 sends the person to a session they have spoken in since", "a row with both marks counts once"
      assert_includes output, "- **Needs from the person:** nothing"
      assert_includes output, "it sends the person to ##{worker.id} (at "
    end
  end

  test "a CarPlay mark carrying nothing_needed stops counting once the session writes past it" do
    followed_up = make_session(title: "followed up from the car")
    followed_up.update!(carplay_fit: "carplay_ok", carplay_fit_reason: "nothing_needed", carplay_fit_source: "carplay", carplay_fit_line_count: 0)
    followed_up.update!(transcript: Array.new(3) { |i| { "type" => "user", "message" => { "content" => "new ask #{i}" } } })

    output = @read.call({})

    assert_includes output, "CarPlay-ok", "the CarPlay mark itself still holds"
    assert_not_includes output, "Needs from the person", "but nothing_needed was about the state before the new ask"
  end
end
