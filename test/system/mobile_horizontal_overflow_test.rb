require "application_system_test_case"
require "support/fake_parameter_store"
require "mocha/minitest"

# Horizontal overflow is the failure mode phone users actually report: a control
# runs past the right edge and is either unreachable or forces the whole page to
# scroll sideways. It is also trivially easy to reintroduce — one `flex` row that
# cannot wrap, or one long unbreakable token (a session id, a branch name, a
# `bin/rails ...` snippet) in a column without `min-w-0`, and the page is wide again.
#
# So this asserts the invariant directly, per page, at a phone width: the document
# never scrolls sideways, and no control is clipped past an overflow-hidden
# ancestor. It is deliberately about geometry rather than about any one utility
# class, so a future refactor that keeps the page usable keeps the test green.
class MobileHorizontalOverflowTest < ApplicationSystemTestCase
  # The probe and the two assertions live in test/support so a screen with its
  # own setup can reuse them rather than reimplement them.
  include MobileOverflowAssertions
  # `github_issue` — the Issues page's GitHub half has to be built from literals,
  # never fetched, or the geometry assertion measures whatever GitHub returned.
  include IssuesHelpers

  setup do
    page.driver.browser.manage.window.resize_to(MOBILE_WIDTH, MOBILE_HEIGHT)
  end

  teardown do
    page.driver.browser.manage.window.resize_to(1400, 900)
  end

  # A title with no break opportunity is the hardest case for the session grid,
  # so every fixture below carries one.
  LONG_TOKEN_TITLE = "Fix flaky test_session_state_machine_transitions_from_waiting_to_running".freeze

  def create_session(**overrides)
    Session.create!({
      title: LONG_TOKEN_TITLE,
      prompt: "Investigate the failure and land a fix.",
      status: :waiting,
      agent_runtime: "claude_code",
      git_root: "https://github.com/test/repo.git",
      branch: "feature/a-fairly-long-branch-name-for-overflow-testing"
    }.merge(overrides))
  end

  # The agent root a hierarchy node is identified by. Stamped after create because
  # it lives in metadata the model owns rather than in an attribute.
  def with_agent_root(session, key)
    session.update!(metadata: (session.metadata || {}).merge("agent_root_key" => key))
    session
  end

  def create_trigger
    trigger = Trigger.new(
      name: "nightly-catalog-resolve-and-cache-warm",
      prompt_template: "Resolve the AIR catalog and warm the cache.",
      status: "enabled",
      agent_root_name: AgentRootsConfig.all.first.name,
      model: "sonnet",
      effort: "medium",
      last_dropped_at: 5.minutes.ago,
      last_drop_reason: "enqueue_messages_off"
    )
    trigger.trigger_conditions.build(
      condition_type: "schedule",
      configuration: { "unit" => "hours", "interval" => 6, "timezone" => "UTC" }
    )
    trigger.save!
    trigger
  end

  test "sessions index does not overflow horizontally on a phone" do
    create_session(status: :failed)
    create_session(title: "Short one", status: :needs_input)

    # Every status, the way the UI asks for it: an explicit Filters submit with
    # nothing ticked. A bare "/" defaults to needs_input alone, which would filter
    # the long-token session out and leave this first assertion measuring a page
    # whose only card is "Short one" — no unbreakable token on it at all.
    visit root_path(every_status_params)
    assert_text LONG_TOKEN_TITLE
    assert_text "Short one"

    assert_no_horizontal_overflow("sessions index")

    # The Filters section is the densest block in the phone-width sidebar: a wrapping
    # row of five status pills, a segmented scheduling-class control, and — behind the
    # Advanced disclosure — the widest inputs on the page. The disclosure's contents
    # are display:none until it is open, so a closed <details> would prove nothing
    # about them.
    page.execute_script("document.querySelector('details').open = true")
    assert_no_horizontal_overflow("sessions index with Filters > Advanced open")

    # A multi-status selection must not widen it either — the pills have to wrap.
    # Both statuses are ticked explicitly rather than one of them being inherited
    # from whatever the visit above left ticked: "every status" renders as *no*
    # pill ticked, so a single check would apply a one-status filter and this
    # assertion would stop being about a multi-status selection at all. The two
    # guards pin that starting state, so a change that pre-ticks a box shows up
    # here rather than in a silently idempotent `check`.
    assert_not find("#status-filter-failed", visible: :all).checked?
    assert_not find("#status-filter-needs-input", visible: :all).checked?
    check "status-filter-failed", allow_label_click: true
    check "status-filter-needs-input", allow_label_click: true
    click_on "Apply filters"
    # The summary lists the applied statuses in STATUS_FILTER_OPTIONS order (the
    # form's DOM order, which is the order the browser submits them), not in the
    # order the boxes were ticked above.
    assert_text "showing needs input and failed"
    assert_text LONG_TOKEN_TITLE
    assert_text "Short one"

    assert_no_horizontal_overflow("sessions index with a multi-status filter applied")
  end

  # 320px is the narrowest phone the mobile QA pass asks for, and it is a genuinely
  # different case from 375px rather than a smaller version of it. The session grid
  # sizes its tracks with `minmax(<floor>, 400px)`, and a grid track can never
  # resolve below its own floor — so a 320px floor stops fitting the moment the
  # grid's content box is narrower than 320px, which the page's own `px-4` gutter
  # guarantees at a 320px viewport (288px of grid). `justify-center` then centres
  # the too-wide track by hanging it off *both* edges, and the card breaks out of
  # the content column every other element on the page stays inside (issue #803).
  #
  # What that costs is measured here as containment rather than as document scroll,
  # because at exactly 320px the two halves of the overhang cancel: the card lands
  # on 0..320 in a 320px viewport, so `document.scrollWidth` reports nothing wrong
  # while the card is visibly 16px outside its column on each side — and one pixel
  # narrower than 320 it *is* a sideways scroll. So both are asserted: the card
  # stays inside its grid, and the document still does not scroll.
  #
  # The 375px test above cannot see any of this: there the track resolves to 343px
  # and fits, so the bug lives entirely below that width.
  test "session cards stay inside the page's content column at the narrowest phone width" do
    create_session(status: :failed)
    create_session(title: "Short one", status: :needs_input)

    page.driver.browser.manage.window.resize_to(NARROW_WIDTH, MOBILE_HEIGHT)

    # A flat sort view, explicitly: the dashboard's default is Your board, which
    # renders ROWS rather than cards and so has no grid track to measure. The card
    # grid this test is about lives in the two flat sort views now.
    visit root_path(every_status_params(view: SessionsController::VIEW_MODE_CREATED_DESC))
    assert_text LONG_TOKEN_TITLE
    assert_text "Short one"

    # The precondition the bug needs, stated rather than assumed. resize_to sizes
    # the window and the browser subtracts its own furniture, so the viewport this
    # actually got is whatever it is — what has to hold is that the grid ends up
    # narrower than the 320px floor, or there is nothing here to regress.
    grid_width = page.evaluate_script(
      "(function () { const g = document.querySelector('#sessions_grid'); " \
      "return g ? g.getBoundingClientRect().width : null })()"
    )
    assert grid_width, "no #sessions_grid rendered, so there is no card grid to measure"
    assert_operator grid_width, :<, 320,
      "the grid is #{grid_width}px wide at a #{NARROW_WIDTH}px viewport, which is not narrow " \
      "enough to exercise the track floor this test is about"

    escaped = cards_outside_their_grid
    assert_empty escaped,
      "session cards hang outside the page's content column at a #{NARROW_WIDTH}px viewport, " \
      "so their footer controls sit outside the gutter every other element respects:\n  #{escaped.join("\n  ")}"

    assert_no_horizontal_overflow("sessions index at #{NARROW_WIDTH}px")

    page.save_screenshot(Rails.root.join("tmp/screenshots/proof-sessions-index-320.png").to_s)
  end

  # How far each session card sticks out of the grid that lays it out, described
  # only when it sticks out at all.
  #
  # This is the probe the 320px case needs and the two page-level ones cannot
  # give: a grid track wider than its own container overhangs symmetrically under
  # `justify-center`, so the document's scroll width can be clean while every card
  # on the page is outside the column. Comparing the card against its grid — not
  # against the viewport — is what sees that.
  #
  # Every card grid on the page is measured, not just the first. There is one today
  # — the flat sort views render `#sessions_grid` — but the point of a regression
  # test is to notice the day that stops being true.
  def cards_outside_their_grid
    page.evaluate_script(<<~JS)
      (function () {
        const grids = document.querySelectorAll("#sessions_grid");
        if (!grids.length) return ["no card grid on the page"];
        return Array.from(grids).flatMap((grid) => {
          const g = grid.getBoundingClientRect();
          return Array.from(grid.children)
            .map((el) => {
              const b = el.getBoundingClientRect();
              const out = Math.round(Math.max(g.left - b.left, b.right - g.right));
              return out > 1 ? out + "px outside " + (grid.id || grid.className.split(" ")[0]) +
                ": " + JSON.stringify((el.innerText || "").trim().slice(0, 40)) : null;
            })
            .filter(Boolean);
        });
      })()
    JS
  end

  # Your board is the desktop default and puts a PR-carrying card in each
  # category's grid beside its drag handle; the reported failure mode is the LAST
  # control on a card landing past the right edge.
  test "Your board does not overflow horizontally on a phone" do
    url = "https://github.com/o/r/pull/9"
    create_session(status: :needs_input, scheduling_class: SessionGenesis::PRIORITY, precedence: 900,
      custom_metadata: {
        "github_pull_request_urls" => [ url ],
        "github_pull_request_statuses" => { url => "open" },
        "github_pull_request_ci_statuses" => { url => "pass" }
      })
    create_session(title: "Short one", status: :needs_input,
      scheduling_class: SessionGenesis::SPOT, precedence: 10)

    visit root_path(every_status_params(view: SessionsController::VIEW_MODE_BOARD_V2))
    assert_text LONG_TOKEN_TITLE
    assert_text "Short one"

    assert_no_horizontal_overflow("Your board")
    page.save_screenshot(Rails.root.join("tmp/screenshots/proof-your-board-375.png").to_s)

    # And at the narrowest phone still in use.
    page.driver.browser.manage.window.resize_to(NARROW_WIDTH, MOBILE_HEIGHT)
    visit root_path(every_status_params(view: SessionsController::VIEW_MODE_BOARD_V2))
    assert_text "Short one"

    assert_no_horizontal_overflow("Your board at #{NARROW_WIDTH}px")
    page.save_screenshot(Rails.root.join("tmp/screenshots/proof-your-board-320.png").to_s)
  end

  # The transcript-scan notice is new markup on the busiest page, and it is the one
  # element on it whose text is a full sentence rather than a label — so it is the
  # shape most likely to widen the results header on a phone.
  test "the transcript-scan notice does not overflow horizontally on a phone" do
    create_session(title: "Kestrel session", status: :needs_input,
      transcript: [ { "type" => "assistant", "message" => { "content" => "the kestrel manoeuvre worked" } } ])

    # Every status, the way the UI asks for it (see every_status_params). A bare
    # `status:` param is inert, since the controller only reads it alongside the
    # Filters submit marker.
    visit root_path(every_status_params(q: "kestrel manoeuvre", search_contents: "1"))
    # The notice renders whenever q and search_contents are present, match or no
    # match, so it alone would not prove the result it sits above is non-empty.
    assert_text "Transcript scan complete"
    assert_text "Kestrel session"

    assert_no_horizontal_overflow("sessions index with a completed transcript scan")
    scroll_to_scan_notice
    page.save_screenshot(Rails.root.join("tmp/screenshots/content-scan-complete-375.png").to_s)

    # A budget of zero forces the "stopped early" branch, which is the amber notice
    # and the one a phone reader most needs to be able to read in full.
    previous = ENV["ZIMMER_CONTENT_SEARCH_BUDGET_SECONDS"]
    ENV["ZIMMER_CONTENT_SEARCH_BUDGET_SECONDS"] = "0"
    begin
      # Stated again rather than inherited from the cookie the visit above wrote:
      # a filter has to be asked for where it is asserted, or dropping it here
      # would go unnoticed.
      visit root_path(every_status_params(q: "kestrel manoeuvre", search_contents: "1"))
      assert_text "Transcript scan stopped early"

      assert_no_horizontal_overflow("sessions index with an incomplete transcript scan")
      scroll_to_scan_notice
      page.save_screenshot(Rails.root.join("tmp/screenshots/content-scan-incomplete-375.png").to_s)
    ensure
      ENV["ZIMMER_CONTENT_SEARCH_BUDGET_SECONDS"] = previous
      ENV.delete("ZIMMER_CONTENT_SEARCH_BUDGET_SECONDS") if previous.nil?
    end
  end

  # save_screenshot captures the viewport, and the notice sits below the phone-width
  # filter sidebar — so the evidence has to be scrolled to before it is taken.
  def scroll_to_scan_notice
    page.execute_script(<<~JS)
      const el = Array.from(document.querySelectorAll("div"))
        .find((d) => /Transcript scan/.test(d.textContent) && d.children.length === 0);
      if (el) el.scrollIntoView({ block: "center" });
    JS
  end

  test "session detail does not overflow horizontally on a phone" do
    session = create_session

    visit session_path(session)
    assert_text LONG_TOKEN_TITLE

    assert_no_horizontal_overflow("session detail")
  end

  # A voice Merge sign-off shows the PR Zimmer read back (one unbreakable URL)
  # and the read-back itself under the person's words, and an ordinary Live Mode
  # answer shows the assistant line it answered.
  test "a Live Mode sign-off's read-back does not overflow horizontally on a phone" do
    pr = "https://github.com/a-long-organisation-name/an-even-longer-repository-name/pull/12345"
    session = create_session(status: :needs_input)
    session.human_messages.create!(
      author: "tadasant", channel: HumanMessage::LIVE_MODE, content: "Yes.", occurred_at: Time.utc(2026, 11, 13, 6, 40),
      provenance: { "entry_point" => "live_mode.authorize_merge", "surface" => "carplay", "heard" => "spoken",
                    "confirmed_pr_url" => pr, "relayed_message" => "Merge #{pr}",
                    "read_back" => "Merge an-even-longer-repository-name pull request 12345, from the session \"#{LONG_TOKEN_TITLE}\"?" }
    )
    session.human_messages.create!(
      author: "tadasant", channel: HumanMessage::LIVE_MODE, content: "Merge it.", occurred_at: Time.utc(2026, 11, 13, 6, 30),
      provenance: { "entry_point" => "live_mode.follow_up", "surface" => "carplay", "heard" => "spoken",
                    "replying_to" => "#{LONG_TOKEN_TITLE} is held. Should I merge it?", "relayed_message" => "Merge #{pr}" }
    )

    session.human_messages.create!(
      author: "tadasant", channel: HumanMessage::LIVE_MODE, content: "Great. Merge it", occurred_at: Time.utc(2026, 11, 13, 6, 20),
      provenance: { "entry_point" => "live_mode.authorize_merge", "surface" => "carplay", "heard" => "spoken",
                    "confirmed_pr_url" => pr, "relayed_message" => "Merge #{pr}" }
    )
    { "unedited" => "#{LONG_TOKEN_TITLE}: may I merge it?", "edited" => "May I merge #{pr}?", "unknown" => nil }.each_with_index do |(state, question), i|
      session.human_messages.create!(
        author: "tadasant", channel: HumanMessage::SLACK, content: "yes", occurred_at: Time.utc(2026, 11, 13, 7, i),
        provenance: { "entry_point" => "slack.operator_dm_reply", "slack_channel" => "DM", "replying_to" => question,
                      "replying_to_edit_state" => state }.compact
      )
    end

    visit session_path(session)
    open_provenance_panels
    assert_selector "[data-live-mode-read-back]", text: "Yes to merging #{pr}. Zimmer's question:"
    assert_selector "[data-live-mode-read-back]", text: "Yes to merging #{pr}, the PR the conversation had open."
    assert_selector "[data-live-mode-replying-to]", text: "Answering the Live Mode assistant"

    assert_no_horizontal_overflow("session detail with a Live Mode merge sign-off")
    page.execute_script("document.querySelector('[data-live-mode-read-back]').scrollIntoView({ block: 'center' })")
    page.save_screenshot(Rails.root.join("tmp/screenshots/proof-live-mode-read-back-375.png").to_s)

    OperatorDmEditCheck::STATEMENTS.each do |state, statement|
      assert_selector "[data-operator-dm-edit-state=#{state}]", text: statement, count: 1
    end
    page.execute_script("document.querySelector('[data-operator-dm-edit-state=edited]').scrollIntoView({ block: 'center' })")
    page.save_screenshot(Rails.root.join("tmp/screenshots/proof-operator-dm-edit-state-375.png").to_s)
  end

  # The goal check panel's details carry PR references — owner/repo#N, one
  # unbreakable token each — and with two live PRs a detail names both. That is
  # the row most likely to set the panel's width.
  test "the goal check panel does not overflow horizontally on a phone" do
    pr = "https://github.com/a-long-organisation-name/an-even-longer-repository-name/pull/12345"
    other = "https://github.com/a-long-organisation-name/another-long-repository-name/pull/67890"
    session = create_session(
      status: :needs_input,
      goal: "open-reviewed-green-pr",
      custom_metadata: {
        "github_pull_request_urls" => [ pr, other ],
        "github_pull_request_statuses" => { pr => "open", other => "open" },
        "github_pull_request_ci_statuses" => { pr => "fail", other => "pending" },
        "github_pull_request_goal_facts" => {
          pr => { "verification_section" => false, "verification_checked_boxes" => 0, "unchecked_boxes" => 3, "labels" => [] },
          other => { "verification_section" => true, "verification_checked_boxes" => 2, "unchecked_boxes" => 0, "labels" => [ "ready to merge" ] }
        }
      }
    )

    visit session_path(session)
    assert_selector "#session_#{session.id}_goal_check [data-goal-check-verdict=unmet]"
    assert_text "Goal check"

    assert_no_horizontal_overflow("session detail with a goal check")
  end

  # The approval banner is the densest row on the session page: three action
  # buttons in one flex row, above a request summary that is one unbreakable
  # `tool_name: message` string. A non-wrapping row puts Dismiss off the edge.
  #
  # The two banners are checked on separate sessions because they cannot coexist:
  # a live elicitation clears any lost-elicitation marker on its session.
  test "a live approval banner does not overflow horizontally on a phone" do
    session = create_session(status: :running)
    Elicitation.create!(
      session: session,
      request_id: "req-#{SecureRandom.hex(8)}",
      mode: "form",
      message: "Reveal the production database password for the staging migration?",
      requested_schema: { "type" => "object", "properties" => { "environment" => { "type" => "string" } } },
      meta: {},
      tool_name: "op_read",
      expires_at: 1.hour.from_now
    )

    visit session_path(session)
    assert_text "Action Approval Required"

    assert_no_horizontal_overflow("session detail with an approval banner")
  end

  # The stalled-hold banner is the longest prose block on the session page: a
  # frozen gate sentence, an "as of" line carrying an ISO timestamp, and a
  # re-check line carrying a second one. ISO timestamps are unbreakable tokens,
  # which is signature 4 — so the phone width is where this one would go wide.
  test "a stalled spot-hold banner does not overflow horizontally on a phone" do
    session = create_session(status: :waiting, scheduling_class: SessionGenesis::SPOT)
    session.update!(metadata: (session.metadata || {}).merge(
      SpotSessionHold::HELD_AT => 11.hours.ago.utc.iso8601,
      SpotSessionHold::HELD_REASON => "fleet_at_cap",
      SpotSessionHold::HELD_DETAIL => "Holding spot sessions: 5 of 5 session slots taken (17 more turns " \
                                      "waiting for one of the 12 worker slots, not counted). Every session " \
                                      "a worker is running counts, priority included — priority work is " \
                                      "meant to crowd spot work out. Raise the limit on /inference to widen it.",
      SpotSessionHold::HELD_RETRY_AT => 10.hours.ago.utc.iso8601,
      SpotSessionHold::HELD_COUNT => 145,
      SpotSessionHold::HELD_TURN => SpotSessionHold::TURN_RESUME
    ))

    visit session_path(session)
    assert_text "Spot hold stalled"

    assert_no_horizontal_overflow("session detail with a stalled spot-hold banner")
    page.save_screenshot("tmp/screenshots/proof-stalled-spot-hold-375.png")
  end

  # The hold banner's waiting line at its longest — five days, 127 holds, past
  # the ceiling, with the sentence about the lane under it — and the box a
  # starvation-admitted session shows once it is running. Both carry ISO stamps,
  # which are signature 4 (tadasant/zimmer#693).
  test "a starved spot-hold banner and the starvation admission box do not overflow on a phone" do
    AppSetting.editable.update!(spot_starvation_age_ceiling_hours: 24)
    session = create_session(status: :waiting, scheduling_class: SessionGenesis::SPOT)
    session.update!(metadata: (session.metadata || {}).merge(
      SpotSessionHold::HELD_AT => 30.minutes.ago.utc.iso8601,
      SpotSessionHold::HELD_SINCE => 5.days.ago.utc.iso8601,
      SpotSessionHold::HELD_REASON => "at_utilization_limit",
      SpotSessionHold::HELD_DETAIL => "Holding spot sessions: weekly window has spent its spot budget " \
                                      "($0.00 of $18,950.11 left), averaged across all 7 accounts. Spot work " \
                                      "resumes as the window's pacing curve catches up. Priority sessions are unaffected.",
      SpotSessionHold::HELD_RETRY_AT => 30.minutes.from_now.utc.iso8601,
      SpotSessionHold::HELD_COUNT => 127,
      SpotSessionHold::HELD_TURN => SpotSessionHold::TURN_START
    ))

    visit session_path(session)
    assert_text "Held for quota headroom"
    assert_selector "[data-spot-hold-waiting]", text: /127 holds so far/
    assert_selector "[data-spot-hold-waiting]", text: /past the 24 hours starvation age ceiling/

    assert_no_horizontal_overflow("session detail with a starved spot-hold banner")
    page.save_screenshot("tmp/screenshots/proof-starved-spot-hold-375.png")

    admitted = create_session(status: :running, scheduling_class: SessionGenesis::SPOT)
    admitted.update!(metadata: (admitted.metadata || {}).merge(
      SpotSessionHold::STARVATION_ADMITTED_AT => 10.minutes.ago.utc.iso8601,
      SpotSessionHold::STARVATION_ADMITTED_AFTER_HOLDS => 127,
      SpotSessionHold::STARVATION_ADMITTED_AFTER_SECONDS => 5.days.to_i
    ))

    visit session_path(admitted)
    assert_selector "[data-spot-starvation-admission]", text: /Admitted by the starvation lane/

    assert_no_horizontal_overflow("session detail with a starvation admission box")
    page.save_screenshot("tmp/screenshots/proof-starvation-admission-375.png")
  end

  # The banner's fourth headline: a hold record the session's own class has
  # overtaken. It carries the longest prose the box can hold — the frozen gate
  # sentence, then the sentence that settles it — and it drops the button that
  # used to be the row's widest child, so its geometry is not the geometry the
  # case above measures (#423).
  test "a spot-hold banner a promotion has overtaken does not overflow horizontally on a phone" do
    session = create_session(status: :waiting, scheduling_class: SessionGenesis::PRIORITY)
    session.update!(metadata: (session.metadata || {}).merge(
      SpotSessionHold::HELD_AT => 8.minutes.ago.utc.iso8601,
      SpotSessionHold::HELD_REASON => "at_utilization_limit",
      SpotSessionHold::HELD_DETAIL => "Holding spot sessions: the weekly window is at 91% of the 80% spot " \
                                      "budget, averaged across all 4 accounts. Spot work resumes as the " \
                                      "window's pacing curve catches up. Priority sessions are unaffected.",
      SpotSessionHold::HELD_RETRY_AT => 53.minutes.from_now.utc.iso8601,
      SpotSessionHold::HELD_COUNT => 52,
      SpotSessionHold::HELD_TURN => SpotSessionHold::TURN_START
    ))

    visit session_path(session)
    assert_text "Spot hold no longer applies"
    assert_text "the spot gate does not hold priority sessions"
    assert_no_text "Make this session priority"

    assert_no_horizontal_overflow("session detail with a promotion-superseded spot-hold banner")
    page.save_screenshot("tmp/screenshots/proof-promoted-spot-hold-375.png")
  end

  # The banner's fifth headline: a priority session took this one's slot. Its
  # geometry differs from both cases above — it carries the longest `spot_pause_detail`
  # Zimmer writes, and unlike the promotion case it keeps the button, so the row's
  # widest child is back.
  test "a preemption banner does not overflow horizontally on a phone" do
    beneficiary = create_session(status: :running, scheduling_class: SessionGenesis::PRIORITY)
    session = create_session(status: :waiting, scheduling_class: SessionGenesis::SPOT)
    session.update!(metadata: (session.metadata || {}).merge(
      SpotSessionPause::PAUSED_AT => 12.minutes.ago.utc.iso8601,
      SpotSessionPause::PAUSED_REASON => SpotSessionPause::PREEMPTED_REASON,
      SpotSessionPause::PAUSED_DETAIL =>
        "Preempted by a priority session. Session ##{beneficiary.id} is priority, and priority work " \
        "is never held by the concurrency limit — but it does count toward it, and the fleet was at " \
        "10 of 10 session slots. This spot session was the lowest-ranked one running " \
        "(precedence-first, the spot queue's own order), so it yields the slot. Nothing is cancelled: " \
        "it sleeps in the spot queue and the ceiling sweep resumes it, highest precedence first, as " \
        "soon as the fleet is back under its limit.",
      SpotSessionPause::PAUSED_COUNT => 1,
      SpotSessionPause::PREEMPT_MARKED_AT => 12.minutes.ago.utc.iso8601,
      SpotSessionPause::PREEMPT_FOR_SESSION => beneficiary.id,
      SpotPreemption::COUNT => 1,
      "paused_by" => SpotSessionPause::PAUSED_BY
    ))

    visit session_path(session)
    assert_text "Preempted by a priority session"
    assert_text "it gave its session slot to a priority session"

    assert_no_horizontal_overflow("session detail with a preemption banner")
    page.save_screenshot("tmp/screenshots/proof-preemption-banner-375.png")
  end

  # An injected SKILL.md reaches the transcript as an `isMeta` line, and the
  # timeline draws it collapsed: a muted digest row carrying the skill's name, an
  # approximate token count and a disclosure. The name is a long hyphenated token
  # with no break opportunity, on a flex row — signature 1 and signature 4 at
  # once — and the same row then has to survive being expanded into the whole
  # skill body.
  SKILL_NAME = "recover-from-compaction-thrashing".freeze

  # A realistic base directory — an absolute path with no space in it, which is
  # what a skill injection actually carries, and what the markdown case below
  # reuses. It used to be shortened, because transcript prose had no
  # `overflow-wrap: break-word` and a real path ran ~150px past a 360px viewport
  # (tadasant/zimmer#919). `.prose-session` now breaks it, so neither fixture has
  # to lie about its input.
  SKILL_PATH = "/home/rails/.zimmer/clones/zimmer/.claude/skills/#{SKILL_NAME}".freeze

  SKILL_DUMP = <<~TEXT.freeze
    Base directory for this skill: #{SKILL_PATH}

    # Recover From Compaction Thrashing

    #{(1..40).map { |i| "#{i}. Delegate the verbose call to a subagent so the raw output never reaches your own thread." }.join("\n")}
  TEXT

  test "a collapsed runtime notice does not overflow horizontally on a phone" do
    # Deliberately not a running session: a running one polls and broadcasts, and
    # a morph mid-test re-renders the transcript panel from server HTML that
    # carries no `open`, closing it back up under the assertions below.
    session = create_session(transcript: [
      { "type" => "user", "uuid" => "meta-skill", "isMeta" => true,
        "message" => { "role" => "user", "content" => [ { "type" => "text", "text" => SKILL_DUMP } ] } }
    ])

    visit session_path(session)

    # The transcript panel ships collapsed, and its contents have no geometry
    # until it is open. Opened by script rather than by clicking its <summary>,
    # the way pwa_reopen_recovery_test.rb does: this test is about the notice
    # inside the panel, not about the panel's own affordance.
    page.execute_script(%(document.querySelector('details[data-controller~="transcript-panel"]').open = true))
    assert_selector "details[data-controller~='transcript-panel'][open]"
    assert_text SKILL_NAME

    assert_no_horizontal_overflow("session detail with a collapsed runtime notice")
    page.save_screenshot("tmp/screenshots/proof-collapsed-runtime-notice-375.png")

    # And expanded: the body is the thing that was burying the conversation, so
    # it is also the thing most likely to run wide once it is on screen.
    find("summary", text: SKILL_NAME).click
    assert_selector "details.group\\/notice[open]"
    assert_text "Recover From Compaction Thrashing"

    assert_no_horizontal_overflow("session detail with an expanded runtime notice")
  end

  # The transcript is rendered markdown, and the two shapes agents write most
  # often are the two that cannot shrink: a table, whose min-content width is the
  # sum of its columns, and an absolute path, which is one token with no break
  # opportunity. Both used to set the width of the whole document rather than
  # their own box (tadasant/zimmer#919) — the table because the
  # `overflow-x-auto` on `.table-wrapper` was written against `.prose` and
  # `.prose-session` carries the typography plugin's declarations without the
  # literal class name, so the rule never matched inside a transcript.
  #
  # Asserting the geometry rather than the utility classes: what has to hold is
  # that the page does not scroll sideways and that the table scrolls inside its
  # wrapper instead.
  MARKDOWN_BODY = <<~MD.freeze
    Base directory for this skill: #{SKILL_PATH}

    | File | What it does |
    | --- | --- |
    | `#{SKILL_PATH}/SKILL.md` | the skill body |
  MD

  test "a transcript markdown table and a long path do not overflow horizontally on a phone" do
    session = create_session(transcript: [
      { "type" => "assistant", "uuid" => "md-body", "timestamp" => "2025-11-12T12:00:00Z",
        "message" => { "role" => "assistant", "content" => [ { "type" => "text", "text" => MARKDOWN_BODY } ] } }
    ])

    # `visit` opens every transcript panel on the page, so the markdown below has
    # geometry by the time the probes run.
    visit session_path(session)
    assert_text "Base directory for this skill"

    assert_no_horizontal_overflow("session detail with a markdown table and a long path")
    page.save_screenshot("tmp/screenshots/proof-transcript-markdown-375.png")

    # The table has to be the thing that scrolls. A wrapper that merely fits
    # would mean the table was clipped or the page had gone wide instead, so
    # assert the overflow is real *and* contained. Asserted present first: a
    # renderer that stopped emitting the wrapper is one of the regressions this
    # case is for, and it should read as a missing element rather than as a
    # `null` dereference inside the probe.
    assert_selector ".prose-session .table-wrapper", visible: :all
    wrapper = page.evaluate_script(<<~JS)
      (function () {
        const el = document.querySelector(".prose-session .table-wrapper");
        return [el.scrollWidth, el.clientWidth, getComputedStyle(el).overflowX];
      })()
    JS
    scroll_width, client_width, overflow_x = wrapper
    assert_equal "auto", overflow_x, "the markdown table's wrapper does not scroll on a phone"
    assert scroll_width > client_width,
      "expected the table to be wider than its wrapper (#{scroll_width} vs #{client_width}) — " \
      "the fixture is no longer exercising the overflow this case is about"

    # 320px is the narrowest phone the mobile QA pass asks for, and the width at
    # which a break-opportunity-free token has the least room to fit.
    page.driver.browser.manage.window.resize_to(NARROW_WIDTH, MOBILE_HEIGHT)
    visit session_path(session)
    assert_text "Base directory for this skill"

    assert_no_horizontal_overflow("session detail with a markdown table and a long path at 320px")
  end

  test "a lost-elicitation banner does not overflow horizontally on a phone" do
    session = create_session(status: :needs_input, metadata: {
      "lost_elicitation" => {
        "reason" => "stranded",
        "at" => Time.current.iso8601,
        "request_id" => "req-abc123",
        "summary" => "op_read: Reveal the production database password for the staging migration"
      }
    })

    visit session_path(session)
    assert_text "Approval request lost"

    assert_no_horizontal_overflow("session detail with a lost-elicitation banner")
  end

  # The session hierarchy panel is the one place on this page where the two
  # assertions above are not enough. Each node is an agent-root badge, a title,
  # an `#id · status`, a genesis pill and sometimes an uncle pill on a single
  # line, indented a further 20px per level of nesting — and when that ran past
  # the right edge the document reported no sideways scroll at all, so the tail
  # of a node was not merely off screen but unreachable (issue #390).
  #
  # `getBoundingClientRect` measures where an element actually is, whatever an
  # ancestor does with the overflow, which is why this compares against the
  # viewport directly rather than reusing `overflow_report`.
  #
  # Returns the offending elements described the way the mobile QA pass's Probe 2
  # describes them.
  def elements_past_right_edge(selector)
    page.evaluate_script(<<~JS)
      (function () {
        const limit = document.documentElement.clientWidth;
        const root = document.querySelector(#{selector.to_json});
        if (!root) return ["no element matched " + #{selector.to_json}];
        return Array.from(root.querySelectorAll("*"))
          .filter((el) => el.getBoundingClientRect().right > limit + 1)
          .slice(0, 20)
          .map((el) => el.tagName.toLowerCase() + "." + el.classList.value +
                       " @ " + Math.round(el.getBoundingClientRect().right) + "px");
      })()
    JS
  end

  # Whether the element is entirely inside the viewport — the check a control has to
  # pass to be reachable at all, as opposed to merely being in the DOM.
  def fully_within_viewport?(selector)
    page.evaluate_script(<<~JS)
      (function () {
        const el = document.querySelector(#{selector.to_json});
        if (!el) return false;
        const b = el.getBoundingClientRect();
        return b.top >= -1 && b.left >= -1 &&
               b.bottom <= window.innerHeight + 1 && b.right <= window.innerWidth + 1;
      })()
    JS
  end

  # The non-blank option TEXT of a model <select>, in order — the catalog labels.
  def model_option_labels(selector)
    page.evaluate_script(
      "Array.from(document.querySelector(#{selector.to_json}).options).filter(o => o.value !== '').map(o => o.text)"
    )
  end

  # The non-blank option values of a model <select>, in order. The blank option is
  # the "Default (…)" label and is dropped, so this compares against a plain
  # ModelCatalog list.
  def model_option_values(selector)
    page.evaluate_script(
      "Array.from(document.querySelector(#{selector.to_json}).options).map(o => o.value).filter(v => v !== '')"
    )
  end

  # The computed `padding-left` of the node marked as the current session — the
  # depth indent, which is 8px per level below `sm:` and 20px per level above it.
  def current_node_indent(list_selector)
    page.evaluate_script(
      "getComputedStyle(document.querySelector(#{"#{list_selector} > li[data-current]".to_json})).paddingLeft"
    )
  end

  # A title is legible only if it is not visually cut off, which a `truncate` would
  # be while still passing every measurement above. On a flex item — which every
  # node's title is — scrollWidth and clientWidth are real numbers, so their
  # difference is the part of the title the reader cannot see.
  def assert_title_not_clipped(element, label)
    clipped = page.evaluate_script(
      "arguments[0].scrollWidth - arguments[0].clientWidth", element.native
    )
    assert clipped <= 1, "#{label} is clipped by #{clipped}px instead of wrapping"
  end

  # The capture-gap notice is a prose block with a link, rendered above the human
  # messages when an input channel this hierarchy came in through has no roster
  # mapping behind it (#658). It is the widest thing the Human messages panel can
  # draw — several sentences, an inline link, and no truncation anywhere — so it
  # gets the same geometry check the hierarchy nodes get.
  test "the human-message capture gap notice fits a phone" do
    User.update_all(slack_user_ids: [])
    session = with_agent_root(create_session(status: :running), "zimmer")
    session.update_column(:genesis, SessionGenesis::SLACK)

    visit session_path(session)
    assert_text "Human messages"
    open_provenance_panels
    assert_text "Capture is not configured for Slack"

    panel = "[data-capture-gap='#{HumanMessage::SLACK}']"
    scroll_into_center(find(panel))
    page.save_screenshot("tmp/screenshots/proof-capture-gap-375.png")

    assert_no_horizontal_overflow("session detail with a human-message capture gap")

    past_edge = elements_past_right_edge(panel)
    assert_empty past_edge,
      "the capture-gap notice ends past the #{MOBILE_WIDTH}px viewport:\n  #{past_edge.join("\n  ")}"

    # The remedy link is the one control in the block, and a control the reader
    # cannot reach is the failure this whole test file is about.
    assert_selector "#{panel} a", text: "Open the roster"
  end

  # The "drawn under" pill is a SIXTH control on a node row, and it only appears
  # on the rare node whose indentation is not a spawn edge — so the test above,
  # whose uncle is deliberately a sibling, never renders it. This builds the
  # shape that does: the junior's own spawn parent sits deeper than its uncle,
  # so the walk reaches it through the uncle and the row has to say so.
  test "a node drawn under an uncle stays within the viewport on a phone" do
    origin = with_agent_root(create_session(title: "Origin", status: :needs_input), "zimmer-orchestrator")
    spawn_parent = with_agent_root(
      create_session(title: "Router that actually spawned it", status: :needs_input, parent_session_id: origin.id),
      "zimmer-orchestrator"
    )
    # Keeps LONG_TOKEN_TITLE, so the widest row is also the one carrying the pill.
    junior = with_agent_root(create_session(status: :running, parent_session_id: spawn_parent.id), "zimmer")
    senior = with_agent_root(create_session(title: "Senior that interrupted it", status: :needs_input), "zimmer-orchestrator")
    SessionUncleLink.create!(session: junior, uncle_session: senior, source: "test")

    list = "#session_#{junior.id}_hierarchy"

    visit session_path(junior)
    assert_text "Session hierarchy"
    open_provenance_panels
    within(list) { assert_text "drawn under" }

    scroll_into_center(find(list))
    page.save_screenshot("tmp/screenshots/proof-drawn-under-375.png")

    assert_no_horizontal_overflow("session detail with an uncle-drawn node")

    past_edge = elements_past_right_edge(list)
    assert_empty past_edge,
      "the drawn-under row ends past the #{MOBILE_WIDTH}px viewport, out of reach:\n  #{past_edge.join("\n  ")}"

    # The pill names a session, so it has to be reachable, not merely on-screen.
    assert_selector "#{list} li[data-redrawn] a", text: "##{senior.id}"
  end

  test "session hierarchy nodes stay within the viewport on a phone, unchanged at desktop width" do
    origin = with_agent_root(
      create_session(title: "Gate and claim the mobile overflow bug", status: :needs_input),
      "zimmer-orchestrator"
    )
    router = with_agent_root(
      create_session(
        title: "Implement zimmer#390 (session hierarchy nodes overflow at 375px)",
        status: :needs_input, parent_session_id: origin.id
      ),
      "zimmer-orchestrator"
    )
    # Keeps LONG_TOKEN_TITLE, so the link path renders an unbreakable title.
    worker = with_agent_root(create_session(status: :needs_input, parent_session_id: router.id), "zimmer")
    helper = with_agent_root(
      create_session(title: "Check the Safari case too", status: :needs_input, parent_session_id: worker.id),
      "zimmer"
    )
    # Depth 4 of MAX_DEPTH 8, so the indent is well past the point where a phone
    # row would have run out — and it keeps LONG_TOKEN_TITLE, so the current-node
    # path renders an unbreakable title too.
    current = with_agent_root(create_session(status: :running, parent_session_id: helper.id), "zimmer")
    # The uncle is a sibling rather than an ancestor. An uncle edge is walked
    # downward like a spawn edge, so an uncle nearer the root would re-seat the
    # current session at a shallower depth and quietly change the indent this
    # test is measuring.
    sibling = with_agent_root(
      create_session(title: "Re-route the stalled worker", status: :needs_input, parent_session_id: helper.id),
      "zimmer-orchestrator"
    )
    SessionUncleLink.create!(session: current, uncle_session: sibling, source: "test")

    list = "#session_#{current.id}_hierarchy"

    visit session_path(current)
    assert_text "Session hierarchy"
    open_provenance_panels
    within(list) { assert_text "also senior" }
    # The deepest node is the current one, and it carries every pill the panel can
    # render — so this is the widest row in the widest tree the fixture builds.
    assert_selector "#{list} > li[data-current][data-depth='4']"
    # Captured before the assertions so a failing run uploads the broken layout too.
    # Scrolled into view first: a screenshot is of the viewport, and the panel sits
    # below the fold on a phone.
    scroll_into_center(find(list))
    page.save_screenshot("tmp/screenshots/proof-session-hierarchy-375.png")

    # Deliberately first: the document not scrolling sideways is exactly what made
    # this bug invisible to the page-level check, so run that check and then the
    # per-element one it cannot see.
    assert_no_horizontal_overflow("session detail with a hierarchy")

    past_edge = elements_past_right_edge(list)
    assert_empty past_edge,
      "hierarchy nodes end past the #{MOBILE_WIDTH}px viewport, out of reach:\n  #{past_edge.join("\n  ")}"

    assert_equal "32px", current_node_indent(list), "the depth indent should be 8px per level on a phone"

    # Both title paths, each holding the unbreakable token that would otherwise set
    # its own container's width: a link on another node, a span on the current one.
    assert_title_not_clipped(find("#{list} a", text: LONG_TOKEN_TITLE, match: :first), "a linked node title")
    assert_title_not_clipped(find("#{list} span.font-semibold", text: LONG_TOKEN_TITLE), "the current node title")

    # The uncle pill's detach control (#299) — the one control on this panel, and
    # the SEVENTH thing on the widest row here. A button the reader cannot reach is
    # exactly the failure this file exists for, and this row is where it would
    # happen: the pill is the last thing rendered on the deepest node.
    detach = "#{list} li[data-current] [data-uncle-edge='#{sibling.id}-#{current.id}'] button"
    assert_selector detach
    geometry = page.evaluate_script(<<~JS)
      (function () {
        const el = document.querySelector(#{detach.to_json});
        const box = el.getBoundingClientRect();
        return [Math.round(box.width), Math.round(box.right), document.documentElement.clientWidth];
      })()
    JS
    width, right, limit = geometry
    assert_operator width, :>=, 16, "the detach control is #{width}px wide — too small to tap"
    assert_operator right, :<=, limit + 1,
      "the detach control ends at #{right}px, past the #{limit}px viewport and out of reach"

    # Its own shot, scrolled to the pill: the panel-wide capture above is cut off
    # by the follow-up bar right about where the uncle row starts, so it proves the
    # tree fits and shows nothing about the control.
    scroll_into_center(find("#{list} li[data-current]"))
    page.save_screenshot("tmp/screenshots/proof-uncle-detach-375.png")

    # And the laptop is unchanged: full 20px-per-level indent, nothing past the edge.
    page.driver.browser.manage.window.resize_to(1400, 900)
    visit session_path(current)
    assert_text "Session hierarchy"
    open_provenance_panels

    assert_empty elements_past_right_edge(list), "hierarchy nodes end past the 1400px viewport"
    assert_equal "80px", current_node_indent(list),
      "the depth indent should be the unchanged 20px per level at desktop width"
  end

  # The Quick Router's spot opt-in is a checkbox with a two-line explanation beside
  # it — the description-column-next-to-a-fixed-control shape that overflows the
  # moment the description stops shrinking. It ships on three surfaces, two of them
  # phone-only, and the panel one is what the mobile joystick's Quick Router petal
  # opens, so a phone is the primary way it gets used rather than an afterthought.
  #
  # On all three surfaces it sits inside the Advanced accordion beside the harness
  # and model pickers, so this also proves the accordion: collapsed on arrival, and
  # everything inside it on screen once it is opened.
  test "the Quick Router spot opt-in is on screen and reachable on a phone" do
    visit root_path
    assert_selector "[data-controller='quick-prompt']"

    # Surface 1: the dashboard's full-screen mobile prompt overlay.
    find("button[data-action='quick-prompt#openMobile']").click
    # Collapsed on arrival: typing and hitting Submit is still the whole path.
    assert_no_selector "#quick_prompt_mobile_scheduling_class", visible: true
    mobile_advanced = find("[data-quick-prompt-target='mobileAdvanced'] summary")
    mobile_advanced.click
    assert_selector "#quick_prompt_mobile_scheduling_class", visible: true
    assert_selector "#quick_prompt_mobile_agent_runtime", visible: true
    assert_selector "#quick_prompt_mobile_model", visible: true

    mobile_box = find("#quick_prompt_mobile_scheduling_class")
    assert_not mobile_box.checked?, "the spot opt-in must default to off — priority is the default"
    assert_equal "", find("#quick_prompt_mobile_agent_runtime").value,
      "the harness picker must start blank — blank is what lets the router root's runtime apply"
    assert_equal "", find("#quick_prompt_mobile_model").value,
      "the model picker must start blank — blank is what lets the root's default apply"
    page.save_screenshot("tmp/screenshots/proof-quick-router-spot-mobile-overlay-375.png")

    # Only the per-element probe here, deliberately. The overlay is `fixed inset-0`
    # and locks the page behind it with `body { overflow: hidden }` while it is
    # open, so `overflow_report` would walk every element on the dashboard up to a
    # body that now clips — reporting the view-mode tab strip (legitimately
    # `overflow-x-auto`) and the off-canvas notes drawer as clipped controls. The
    # unobstructed dashboard is already covered by the first test in this file;
    # what this one has to prove is that the overlay's own contents fit.
    past_edge = elements_past_right_edge("[data-quick-prompt-target='mobileOverlay']")
    assert_empty past_edge,
      "the mobile overlay's spot opt-in ends past the #{MOBILE_WIDTH}px viewport, out of reach:\n  #{past_edge.join("\n  ")}"

    # It ticks, and it un-ticks again when the overlay is closed: the choice is
    # per-submission, not a sticky preference the next prompt silently inherits.
    mobile_box.click
    assert mobile_box.checked?
    # Any non-blank option: what matters is that a choice was made, not which.
    # Harness FIRST — picking one rebuilds the model list and resets it to blank,
    # so choosing the model after is what leaves both non-blank for the reset
    # assertions below. The other order would assert nothing about the model.
    find("#quick_prompt_mobile_agent_runtime option:not([value=''])", match: :first).select_option
    find("#quick_prompt_mobile_model option:not([value=''])", match: :first).select_option
    assert_not_equal "", find("#quick_prompt_mobile_model").value
    assert_not_equal "", find("#quick_prompt_mobile_agent_runtime").value
    find("button[data-action='quick-prompt#closeMobile']").click
    find("button[data-action='quick-prompt#openMobile']").click
    # Every knob is per-submission, and the accordion itself closes with them, so
    # the next prompt starts from the same one-box view as the first.
    assert_no_selector "#quick_prompt_mobile_scheduling_class", visible: true
    find("[data-quick-prompt-target='mobileAdvanced'] summary").click
    assert_not find("#quick_prompt_mobile_scheduling_class").checked?,
      "reopening the overlay should start back at the default"
    assert_equal "", find("#quick_prompt_mobile_model").value,
      "reopening the overlay should drop the model choice too"
    assert_equal "", find("#quick_prompt_mobile_agent_runtime").value,
      "reopening the overlay should drop the harness choice too"
    find("button[data-action='quick-prompt#closeMobile']").click

    # Surface 2: the chat-bubble Quick Router panel, which is also what the mobile
    # joystick's quick-router petal opens (joystick_menu#_openChatBubble clicks this
    # same FAB), so proving the panel proves the petal.
    find("#chat-bubble button[aria-label='Open quick router']").click
    # Wait for the panel's open END-STATE class, not just for the checkbox to be
    # findable. The panel slides in from `translate-x-full` — parked entirely off
    # the right edge — over 200ms, and WebDriver's displayedness algorithm ignores
    # the `opacity-0` it travels with, so the checkbox reads as displayed while the
    # panel is still off screen. Probing then would measure the panel where it
    # started rather than where it lands.
    assert_selector "[data-chat-bubble-target='panel'].translate-x-0.opacity-100"
    # The panel carries the same accordion as the dashboard forms, collapsed the
    # same way: nothing new is asked of anyone who just wants to fire a prompt.
    assert_no_selector "[data-chat-bubble-target='spot']", visible: true
    find("[data-chat-bubble-target='advanced'] summary").click
    assert_selector "[data-chat-bubble-target='spot']", visible: true

    bubble_box = find("[data-chat-bubble-target='spot']")
    assert_not bubble_box.checked?, "the panel's spot opt-in must default to off too"
    assert_equal "", find("[data-chat-bubble-target='runtime']").value
    assert_equal "", find("[data-chat-bubble-target='model']").value
    page.save_screenshot("tmp/screenshots/proof-quick-router-spot-chat-bubble-375.png")

    # Per-element only, for the same reason as the overlay above and one more: the
    # panel is `position: fixed`, so it contributes nothing to the document's
    # scrollable overflow and a page-level scrollWidth check cannot see it at all.
    panel_past_edge = elements_past_right_edge("[data-chat-bubble-target='panel']")
    assert_empty panel_past_edge,
      "the Quick Router panel ends past the #{MOBILE_WIDTH}px viewport, out of reach:\n  #{panel_past_edge.join("\n  ")}"

    # The geometry above proves the control is reachable; this proves it is wired.
    # The panel submits over `fetch` rather than as a form, so the checkbox only
    # reaches the server if `chat_bubble#_submit` reads it — the exact "renders but
    # is dropped" failure the controller tests guard from the other side.
    bubble_box.click
    assert bubble_box.checked?

    # Closing the panel drops the choice, however it was closed. The draft text is
    # kept on purpose and the class is not: re-ticking a box is cheap, and a stale
    # tick would silently park a later prompt behind the quota gate.
    find("[data-chat-bubble-target='panel'] button[aria-label='Close']").click
    find("#chat-bubble button[aria-label='Open quick router']").click
    assert_selector "[data-chat-bubble-target='panel'].translate-x-0.opacity-100"
    # The accordion re-collapses with the choices, exactly as the overlay's does.
    assert_no_selector "[data-chat-bubble-target='spot']", visible: true
    find("[data-chat-bubble-target='advanced'] summary").click
    assert_not find("[data-chat-bubble-target='spot']").checked?,
      "reopening the panel should start back at the default"

    find("[data-chat-bubble-target='spot']").click
    find("[data-chat-bubble-target='textarea']").fill_in with: "Sweep the catalog for dangling references"
    find("[data-chat-bubble-target='submitButton']").click
    # The panel slides back out only on a successful create — on an error it stays
    # open with the error line — so its closed end-state is a sync point with no
    # timing window, unlike the success badge, which hides itself after 2.5s.
    #
    # `visible: :all` because this asserts a CLASS, not visibility: the closed panel
    # carries `opacity-0 pointer-events-none` alongside `translate-x-full`, so
    # Capybara's default visibility filter rejects the very state being asserted.
    # The error line is checked too, so a create that failed reports itself here
    # rather than as a confusing miss on the row read below.
    assert_selector "[data-chat-bubble-target='panel'].translate-x-full", visible: :all
    assert_selector "[data-chat-bubble-target='error'].hidden", visible: :all

    created = Session.where("prompt LIKE ?", "%Sweep the catalog for dangling references%").last
    assert created, "the Quick Router panel did not create a session"
    assert_equal SessionGenesis::SPOT, created.scheduling_class,
      "the panel's spot opt-in did not reach the server"
    assert_equal SessionGenesis::WEB_UI, created.genesis

    # Surface 3 is the dashboard's inline desktop prompt row, hidden below `md:`.
    # Check it at a laptop width, where its accordion is the bottom of the form and
    # therefore what would land off the edge if the column could not hold it.
    page.driver.browser.manage.window.resize_to(1400, 900)
    visit root_path
    assert_no_selector "#quick_prompt_desktop_scheduling_class", visible: true
    find("[data-quick-prompt-target='desktopForm'] details summary").click
    assert_selector "#quick_prompt_desktop_scheduling_class", visible: true
    assert_not find("#quick_prompt_desktop_scheduling_class").checked?
    assert_equal "", find("#quick_prompt_desktop_agent_runtime").value
    assert_equal "", find("#quick_prompt_desktop_model").value
    assert_empty elements_past_right_edge("[data-quick-prompt-target='desktopForm']"),
      "the desktop prompt form's Advanced panel ends past the 1400px viewport"
  end

  # The accordion is a phone surface too: the overlay is 375px wide and the open
  # panel holds a full-width <select> plus two lines of help under each control.
  test "the Quick Router Advanced panel fits a phone once it is open" do
    visit root_path
    find("button[data-action='quick-prompt#openMobile']").click
    find("[data-quick-prompt-target='mobileAdvanced'] summary").click
    assert_selector "#quick_prompt_mobile_model", visible: true

    page.save_screenshot("tmp/screenshots/proof-quick-router-advanced-mobile-overlay-375.png")

    # Per-element only, for the same reason the spot test gives: the overlay is
    # `fixed inset-0` over a body that clips while it is open.
    past_edge = elements_past_right_edge("[data-quick-prompt-target='mobileOverlay']")
    assert_empty past_edge,
      "the mobile overlay's Advanced panel ends past the #{MOBILE_WIDTH}px viewport, out of reach:\n  #{past_edge.join("\n  ")}"

    # The bottom edge matters as much as the right one here. A soft keyboard can
    # leave the overlay far shorter than 812px, and the open panel is a few
    # hundred pixels tall, so Submit has to stay reachable — by scrolling the
    # panel, since the textarea above it cannot give any height back.
    page.driver.browser.manage.window.resize_to(MOBILE_WIDTH, 500)
    submit = find("[data-quick-prompt-target='mobileSubmit']")
    page.execute_script("arguments[0].scrollIntoView({ block: 'end' })", submit)
    within_viewport = page.evaluate_script(<<~JS, submit)
      (function (el) {
        const r = el.getBoundingClientRect();
        return r.top >= 0 && r.bottom <= window.innerHeight + 1;
      })(arguments[0])
    JS
    assert within_viewport,
      "with Advanced open on a 500px-tall overlay, Submit cannot be scrolled into view"
  end

  # The pairing the harness picker exists for: a model id belongs to exactly one
  # runtime's catalog, so choosing a harness has to re-scope the model list rather
  # than leave a Claude Code id selected on a Codex submission. Proven in a real
  # browser because the swap is client-side; the server-side half (a mismatched
  # pair is refused whatever the client posts) is in the controller tests.
  test "the Quick Router model list follows the harness that is picked" do
    page.driver.browser.manage.window.resize_to(1400, 900)
    visit root_path
    find("[data-quick-prompt-target='desktopForm'] details summary").click
    assert_selector "#quick_prompt_desktop_model", visible: true

    claude_models = ModelCatalog.model_ids_for("claude_code")
    codex_models = ModelCatalog.model_ids_for("codex")
    assert_equal claude_models, model_option_values("#quick_prompt_desktop_model")
    # The option TEXT is the catalog's label, which on Codex and Pi is the only
    # place a model says it needs a ChatGPT login or is deprecated.
    assert_equal ModelCatalog.models_for("claude_code").map { |m| m[:label] },
      model_option_labels("#quick_prompt_desktop_model")
    page.save_screenshot("tmp/screenshots/proof-quick-router-harness-claude-1400.png")

    select RuntimeRegistry.label_for("codex"), from: "quick_prompt_desktop_agent_runtime"

    assert_equal codex_models, model_option_values("#quick_prompt_desktop_model")
    assert_equal "", find("#quick_prompt_desktop_model").value,
      "switching harness must drop the old runtime's model rather than carry it over"
    assert_selector "#quick_prompt_desktop_model option[value='']",
      text: /Default \(#{Regexp.escape(ModelCatalog.default_for('codex'))}\)/
    assert_equal ModelCatalog.models_for("codex").map { |m| m[:label] },
      model_option_labels("#quick_prompt_desktop_model"),
      "the rebuilt list must carry the catalog labels, not bare ids"
    page.save_screenshot("tmp/screenshots/proof-quick-router-harness-codex-1400.png")
  end

  # The chat bubble's panel is anchored to the bottom and grows UPWARD, so a panel
  # taller than the viewport pushes its own header — and the Close button in it —
  # off the top, where nothing can reach them. The Advanced accordion is what makes
  # it that tall, and a soft keyboard is what makes the viewport that short.
  test "the chat bubble panel stays on screen with Advanced open on a short phone" do
    visit root_path
    find("#chat-bubble button[aria-label='Open quick router']").click
    assert_selector "[data-chat-bubble-target='panel'].translate-x-0.opacity-100"
    find("[data-chat-bubble-target='advanced'] summary").click
    assert_selector "[data-chat-bubble-target='spot']", visible: true

    [ 812, 600, 500, 400 ].each do |height|
      page.driver.browser.manage.window.resize_to(MOBILE_WIDTH, height)
      assert fully_within_viewport?("[data-chat-bubble-target='panel'] button[aria-label='Close']"),
        "at #{MOBILE_WIDTH}x#{height} with Advanced open, the panel's Close button is off screen"
      assert fully_within_viewport?("[data-chat-bubble-target='submitButton']"),
        "at #{MOBILE_WIDTH}x#{height} with Advanced open, Submit is off screen"
    end

    # The controls the cap pushes out of view are reachable by scrolling the body,
    # which is the half of the fix a height cap alone would not give.
    spot = find("[data-chat-bubble-target='spot']")
    page.execute_script("arguments[0].scrollIntoView({ block: 'end' })", spot)
    assert fully_within_viewport?("[data-chat-bubble-target='spot']"),
      "the spot opt-in cannot be scrolled into view on a 400px-tall phone"
    page.save_screenshot("tmp/screenshots/proof-quick-router-bubble-short-viewport-400.png")
  end

  # The chat bubble submits over `fetch`, not as a form, so its two new pickers
  # only reach the server if `chat_bubble#_submit` reads them — the exact "renders
  # but is dropped" failure the controller tests guard from the other side.
  test "the chat bubble's harness and model choices reach the server" do
    visit root_path
    find("#chat-bubble button[aria-label='Open quick router']").click
    assert_selector "[data-chat-bubble-target='panel'].translate-x-0.opacity-100"
    find("[data-chat-bubble-target='advanced'] summary").click

    select RuntimeRegistry.label_for("codex"), from: "quick_prompt_bubble_agent_runtime"
    chosen_model = ModelCatalog.model_ids_for("codex").last
    find("#quick_prompt_bubble_model option[value='#{chosen_model}']").select_option
    page.save_screenshot("tmp/screenshots/proof-quick-router-bubble-advanced-375.png")

    find("[data-chat-bubble-target='textarea']").fill_in with: "Run the catalog sweep on Codex"
    find("[data-chat-bubble-target='submitButton']").click
    assert_selector "[data-chat-bubble-target='panel'].translate-x-full", visible: :all
    assert_selector "[data-chat-bubble-target='error'].hidden", visible: :all

    created = Session.where("prompt LIKE ?", "%Run the catalog sweep on Codex%").last
    assert created, "the Quick Router panel did not create a session"
    assert_equal "codex", created.agent_runtime, "the panel's harness choice did not reach the server"
    assert_equal chosen_model, created.config["model"], "the panel's model choice did not reach the server"
  end

  test "new session form does not overflow horizontally on a phone" do
    visit new_session_path
    assert_selector "form"

    assert_no_horizontal_overflow("new session form")
  end

  test "settings does not overflow horizontally on a phone" do
    visit settings_path
    assert_text "Session Defaults"

    assert_no_horizontal_overflow("settings")
  end

  # The Experimental section is a description column beside a fixed-width switch —
  # the shape that overflows the moment the description stops shrinking. The MCP
  # tool search row carries the longest copy in the section, so it is the one that
  # would push the switch off the right edge.
  test "the experimental MCP tool search toggle is on screen and reachable on a phone" do
    AppSetting.delete_all

    visit settings_path
    assert_text "Experimental"
    assert_text "MCP tool search is"

    toggle = find("#app_setting_mcp_tool_search_enabled", visible: :all)
    assert toggle.checked?, "MCP tool search should render ON by default"

    # Captured before the assertions so a failing run uploads the broken layout too.
    scroll_into_center(find("#experimental-settings"))
    page.save_screenshot("tmp/screenshots/proof-settings-experimental-375.png")

    assert_no_horizontal_overflow("settings with the experimental section")

    # Probe 2: the switch is a fixed-width box at the end of the row, so measure
    # where it actually is rather than trusting the document not to scroll.
    past_edge = elements_past_right_edge("#experimental-settings")
    assert_empty past_edge,
      "the experimental section ends past the #{MOBILE_WIDTH}px viewport, out of reach:\n  #{past_edge.join("\n  ")}"
  ensure
    AppSetting.delete_all
  end

  # The MCP Apps section is the longest checkbox list on the settings page and
  # every row carries an MCP server URL — an unbreakable token in a column that
  # also has to hold a label. That is the shape a phone loses first, and the
  # section is where an operator decides whose HTML runs in their browser, so a
  # checkbox off the right edge is a control they cannot reach.
  test "the MCP Apps allowlist is on screen and reachable on a phone" do
    AppSetting.delete_all
    AppSetting.create!(mcp_apps_enabled: true, mcp_apps_allowed_servers: [ "notion" ])

    visit settings_path
    assert_text "MCP Apps"
    assert_text "Servers allowed to render views"

    assert find("#app_setting_mcp_apps_enabled", visible: :all).checked?

    scroll_into_center(find("#mcp-apps-settings"))
    page.save_screenshot("tmp/screenshots/proof-settings-mcp-apps-375.png")

    assert_no_horizontal_overflow("settings with the MCP Apps section")

    past_edge = elements_past_right_edge("#mcp-apps-settings")
    assert_empty past_edge,
      "the MCP Apps section ends past the #{MOBILE_WIDTH}px viewport, out of reach:\n  #{past_edge.join("\n  ")}"
  ensure
    AppSetting.delete_all
  end

  test "triggers index and detail do not overflow horizontally on a phone" do
    trigger = create_trigger

    visit triggers_path
    assert_text trigger.name
    assert_no_horizontal_overflow("triggers index")

    visit trigger_path(trigger)
    assert_text "Run Now"
    assert_no_horizontal_overflow("trigger detail")

    visit edit_trigger_path(trigger)
    assert_equal "sonnet", find("select[name='trigger[model]']").value
    assert_no_horizontal_overflow("edit trigger form")

    # The prompt-template help lists every placeholder, with inline <code> tokens
    # like {{text|untrusted}} that do not break.
    visit new_trigger_path
    assert_text "{{text|untrusted}}"
    assert_text "the name of whoever wrote them — is fenced the same way, field by field"
    assert_no_horizontal_overflow("new trigger form")
    page.execute_script("document.querySelector('[data-trigger-form-target=\"promptHelp\"]').scrollIntoView({ block: 'end' })")
    page.save_screenshot("tmp/screenshots/proof-trigger-form-prompt-help-375.png")

    # The type list, opened out: no native email or WhatsApp condition, in the card the server
    # renders or the one "Add Condition" builds in the browser.
    click_on "Add Condition"
    assert_selector "[data-trigger-form-target=conditionTypeSelect] option[value=mcp_event]", minimum: 1, visible: :all
    assert_no_selector "[data-trigger-form-target=conditionTypeSelect] option[value=email]", visible: :all
    assert_no_selector "[data-trigger-form-target=conditionTypeSelect] option[value=whatsapp]", visible: :all
    page.execute_script("const s = [...document.querySelectorAll('[data-trigger-form-target=\"conditionTypeSelect\"]')].at(-1); s.size = 8; s.scrollIntoView({ block: 'center' })")
    page.save_screenshot("tmp/screenshots/proof-trigger-form-condition-types-375.png")

    # The script form's help lists what the code is given, as inline <code> tokens too.
    visit new_trigger_path(type: "script")
    assert_selector "code", text: "previous"
    assert_no_horizontal_overflow("new script trigger form")
  end

  # An mcp_event condition carries a slug-prefixed event name and JSON with no break opportunity in
  # it, and the form asks the server live and writes the event types it publishes under the field.
  test "an mcp_event trigger's form and detail do not overflow horizontally on a phone" do
    events = FakeEventsMcpServer.start
    fake = ServersConfig::Server.new("slack-zimmer", { "title" => "Slack (fake)", "type" => "streamable-http", "url" => events.url, "headers" => {} })
    # Array(): a degraded catalog resolves to nil, and this test needs only the one server.
    ServersConfig.stubs(:all).returns(Array(ServersConfig.all).reject { |server| server.name == "slack-zimmer" } + [ fake ])

    trigger = Trigger.new(
      name: "slack-mention-listener-mcp-events-parity-shadow",
      prompt_template: "Parity test for {{event_id}} in {{event.channel_id|id}}",
      status: "enabled",
      agent_root_name: AgentRootsConfig.all.first.name
    )
    trigger.trigger_conditions.build(condition_type: "mcp_event", configuration: {
      "server" => "slack-zimmer", "event_name" => FakeEventsMcpServer::EVENT_NAME,
      "arguments" => { "addressed_to_bot" => true, "channel_ids" => %w[C0BG98BRH7U C0BGHMMDX8T C0BHYV0KKC0 C0BLYG4V95H] },
      "payload_filters" => { "user_id" => %w[U0BFTSUN8MD U0BGU04U6F6] }
    })
    trigger.save!

    visit trigger_path(trigger)
    assert_text FakeEventsMcpServer::EVENT_NAME
    assert_no_horizontal_overflow("mcp_event trigger detail")
    page.save_screenshot("tmp/screenshots/proof-mcp-event-trigger-detail-375.png")

    visit edit_trigger_path(trigger)
    assert_selector "[data-trigger-form-target=mcpEventConfig]", visible: true
    assert_text "Publishes: #{FakeEventsMcpServer::EVENT_NAME}"
    assert_no_horizontal_overflow("mcp_event trigger edit form")
    page.execute_script("document.querySelector('[data-trigger-form-target=\"mcpEventConfig\"]').scrollIntoView({ block: 'start' })")
    page.save_screenshot("tmp/screenshots/proof-mcp-event-trigger-form-375.png")

    visit new_trigger_path(type: "mcp_event")
    assert_selector "[data-trigger-form-target=mcpEventConfig]", visible: true
    assert_no_horizontal_overflow("new mcp_event trigger form")
  ensure
    events&.stop
  end

  # A failed trigger renders an error string it did not choose — an exception
  # message with no break opportunity is the normal case, not the pathological
  # one. Both surfaces show it, so both are measured with one in place.
  UNBREAKABLE_ERROR = "AgentRootsConfig::AgentRootNotFoundError: " \
    "agent_root_name=zimmer-production-deploy-and-verify-nightly-catalog-resolve not found in catalog".freeze

  test "a failed trigger's error does not overflow horizontally on a phone" do
    trigger = create_trigger
    trigger.mark_failed(UNBREAKABLE_ERROR)

    visit triggers_path
    assert_text "Failed"
    assert_no_horizontal_overflow("triggers index with a failed trigger")
    # Uploaded by CI on success too (see the workflow's screenshot step) — an agent
    # session has no local Postgres, so this is where a PR's UI evidence comes from.
    page.save_screenshot("tmp/screenshots/proof-triggers-index-failed-375.png")

    visit trigger_path(trigger)
    assert_text "This trigger failed to fire"
    assert_no_horizontal_overflow("trigger detail with a failed trigger")
    assert_button "Re-arm"
    page.save_screenshot("tmp/screenshots/proof-trigger-detail-failed-375.png")
  end

  # zimmer#448: a trigger may name an agent root the catalog does not carry, which
  # adds a badge to an already-crowded row and a red note to the detail page. The
  # name is the operator's, so it is exactly the unbreakable-token shape.
  UNCATALOGUED_ROOT = "zimmer-production-deploy-and-verify-nightly-catalog-resolve".freeze

  test "a trigger naming a root the catalog does not carry does not overflow on a phone" do
    trigger = create_trigger
    trigger.update_column(:agent_root_name, UNCATALOGUED_ROOT)

    visit triggers_path
    assert_text "Agent root not in catalog"
    assert_no_horizontal_overflow("triggers index with an uncatalogued agent root")
    # Uploaded by CI on success too (see the workflow's screenshot step) — an agent
    # session has no local Postgres, so this is where a PR's UI evidence comes from.
    page.save_screenshot("tmp/screenshots/proof-triggers-index-uncatalogued-root-375.png")

    visit trigger_path(trigger)
    assert_text "#{UNCATALOGUED_ROOT} (not in catalog)"
    assert_no_horizontal_overflow("trigger detail with an uncatalogued agent root")
    page.save_screenshot("tmp/screenshots/proof-trigger-detail-uncatalogued-root-375.png")

    # The edit form has to carry the stored name as an option, or the select falls
    # back to its blank prompt and the operator cannot save the form at all.
    visit edit_trigger_path(trigger)
    assert_select_option_selected(UNCATALOGUED_ROOT)
    assert_no_horizontal_overflow("trigger edit form with an uncatalogued agent root")
  end

  def assert_select_option_selected(value)
    selected = page.evaluate_script(
      "document.querySelector('select#trigger_agent_root_name').value"
    )
    assert_equal value, selected,
      "the edit form's agent-root select fell back to \"#{selected}\" instead of carrying the stored name"
  end

  # The account card only crowds once several accounts are listed, and the email is
  # the token that has to wrap — so this owns both rather than leaning on fixtures.
  # The readings matter too: with them the spot gate renders its live decision and
  # the pool note under it, which is the longest prose on the page.
  #
  # The backlog top-up card below the gate is measured on the same visit. Its clock
  # state is set to `cooling_down` deliberately: that branch renders the longest
  # sentence of the six, so the card is at its widest rather than at its emptiest.
  #
  # Both ceilings are set ABOVE the `agents` worker pool, which is the state that
  # renders the two amber "this ceiling can never be reached" notes — a paragraph
  # each, carrying two numbers and an inline `<code>`, and the widest prose either
  # card's knob column holds.
  test "inference does not overflow horizontally on a phone" do
    AppSetting.editable.update!(spot_gating_enabled: true,
                                spot_reserve_five_hour_pct: 20,
                                spot_reserve_weekly_pct: 20,
                                spot_max_concurrent_sessions: RunningTurns.worker_slots + 2,
                                fleet_idle_max_sessions: RunningTurns.worker_slots + 3,
                                fleet_idle_since: 100.minutes.ago,
                                # Past the cooldown with an empty backlog: the `backlog_quiet`
                                # state, whose sentence is the longest the status box prints.
                                fleet_idle_event_fired_at: 90.minutes.ago)
    WorkBacklogItem.delete_all
    3.times do |i|
      account = ClaudeAccount.create!(
        email: "a-rather-long-account-address-#{i}@subdomain.example.com",
        status: 0,
        priority: i
      )
      ClaudeAccountQuotaSnapshot.create!(
        claude_account: account, utilization_5h: 0.90 - (i * 0.4), utilization_7d: 0.20,
        reset_5h: 2.hours.from_now, reset_7d: 2.days.from_now,
        active_session_count: 1, trigger: "usage_sample"
      )
    end

    # A refused account: its card carries the sentence saying how long it is out.
    refused = claude_accounts(:exceeded)
    refused.quota_snapshots.create!(utilization_5h: 0.1, reset_5h: 1.hour.from_now, status_5h: "allowed",
      utilization_7d: 0.99, reset_7d: 3.days.from_now, status_7d: "allowed", trigger: "scheduled")
    refused.update!(quota_refused_until: 3.days.from_now, quota_refused_window: "7d")

    visit inference_path
    assert_selector "h1"
    assert_selector "#account_card_#{refused.id}", text: /Claude refused a request here for quota/
    assert_selector "#spot-gate-pool-note"
    # The top-up card's four-up knob row and four-up reading row are the two
    # blocks on it that have to collapse below `sm`.
    assert_selector "#app_setting_fleet_idle_quiet_backlog_interval_minutes"
    assert_selector "#fleet-top-up-status"
    assert_selector "#fleet-top-up-sentence", text: /nothing new since the last fire/
    assert_selector "#fleet-top-up-next-fire"
    # The clock cell, which carries a two-line explanation under its value — the
    # tallest and narrowest cell in the four-up reading row.
    assert_selector "#fleet-top-up-idle-since"
    # The two notes, on screen while the geometry is measured.
    assert_selector "#spot-cap-above-worker-pool"
    assert_selector "#fleet-top-up-ceiling-above-worker-pool"
    # The preemption switch and its count line. The switch is the one control on
    # this card that is a full-width sentence rather than a grid cell — it was a
    # third of a column first, and the sentence it has to say does not fit there —
    # so its geometry is not the geometry the knob row above measures.
    assert_selector "#app_setting_spot_preemption_enabled", visible: :all
    assert_selector "#spot-gate-preempted-decision"
    # The starvation age ceiling field and the line that reports the lane — a
    # full-width number input under the grid, and a sentence that names a session
    # id and a duration (tadasant/zimmer#693).
    assert_selector "#app_setting_spot_starvation_age_ceiling_hours"
    assert_selector "#spot-gate-starvation-decision"
    # The rebalancing sentence names accounts by email, and the ranking line
    # beside it lists every one of them — long unbroken tokens, signature 4.
    assert_selector "#account-rebalance-sentence"
    assert_selector "#account-rebalance-ranking", text: /a-rather-long-account-address-0/

    assert_no_horizontal_overflow("inference")

    page.save_screenshot("tmp/screenshots/proof-inference-fleet-top-up-375.png")
  end

  # The Pi tab and the Live key panel carry long unbroken tokens — a store path,
  # a console URL, provider-qualified model ids — which is signature 4, the one
  # Zimmer's UI runs into most. Both states of the console note are checked
  # because they render different markup: a link and a store name, or the path
  # and the setting that would add a link.
  test "the Pi tab and the Live key panel do not overflow horizontally on a phone" do
    store = FakeParameterStore.new
    store.seed_secret(PiAuthProvider::OPENROUTER_API_KEY, "sk-or-v1-a-realistically-long-key-value")

    { linked: "https://secrets-console.example.com/ui/secrets", unlinked: nil }.each do |label, url|
      with_env(SecretsLocation::ENV_STORE_CONSOLE_URL => url,
        SecretsLocation::ENV_STORE_CONSOLE_STORE_NAME => url && "Zimmer production") do
        SecretProviders.stub(:chain, store.chain) do
          visit inference_path(runtime: PiAuthProvider::RUNTIME)
          assert_selector "#pi_panel [data-store-console-note]"
          # Assert the state actually rendered, so a silent fallback to the other
          # branch cannot masquerade as coverage.
          assert_selector "#pi_panel [data-store-console-link]", count: url ? 1 : 0
          assert_no_horizontal_overflow("inference-pi-#{label}")

          visit live_path
          assert_selector "#live-openai-key [data-store-console-note]"
          assert_no_horizontal_overflow("live-key-#{label}")
        end
      end
    end
  end

  # The spot gate's genesis rows are the screen this suite exists for: the table's
  # Action column is the only control there, and it does not fit a phone, so below
  # `sm` the rows render as stacked cards with the button on screen. The card sits
  # on Inference, beside the windows it reads.
  test "spot gate genesis controls are reachable on a phone" do
    visit inference_path
    assert_text "Sessions no trigger started"

    kind = SessionGenesis::SETTABLE_KINDS.first
    assert_selector "#genesis-card-#{kind.key}", visible: true
    assert_selector "#genesis-row-#{kind.key}", visible: :hidden

    within "#genesis-card-#{kind.key}" do
      button = find("input[type=submit], button", match: :first)
      # The layout viewport is narrower than the window once a scrollbar is taken
      # out, so measure against clientWidth rather than the resize_to width.
      right_edge = page.evaluate_script(
        "arguments[0].getBoundingClientRect().right", button.native
      )
      viewport = page.evaluate_script("document.documentElement.clientWidth")
      assert right_edge <= viewport,
        "genesis action button ends at #{right_edge}px, past the #{viewport}px viewport"
    end
  end

  test "health dashboard does not overflow horizontally on a phone" do
    visit health_dashboard_path
    assert_selector "h1"

    assert_no_horizontal_overflow("health dashboard")
  end

  test "the Slack passive listening reading does not overflow horizontally on a phone" do
    saved = ENV[McpEvents::SlackMessage::SERVERS_ENV]
    ENV[McpEvents::SlackMessage::SERVERS_ENV] = "slack-zimmer"
    listener = trigger_conditions(:passive_listen_all_channels_condition)
    feed = listener.trigger.trigger_conditions.new(
      condition_type: "mcp_event", configuration: { "server" => "slack-zimmer", "event_name" => "slack-zimmer__message_posted",
                                                    "serves" => "slack_passive", "arguments" => { "addressed_to_bot" => false },
                                                    "cursor" => "c1" }
    )
    feed.save!(validate: false)

    visit health_dashboard_path
    assert_text "1 of 1 condition fed by MCP events and not polled"

    assert_no_horizontal_overflow("health dashboard with a passive listening feed")
  ensure
    saved.nil? ? ENV.delete(McpEvents::SlackMessage::SERVERS_ENV) : ENV[McpEvents::SlackMessage::SERVERS_ENV] = saved
  end

  # The two panels the health report grew when it stopped reporting `healthy`
  # through a total job outage (#428). Both add their longest content only in the
  # unhealthy state, which is the state nobody looks at on a laptop: Process Health
  # gains a four-up figure grid and a paragraph explaining that its zeros are "not
  # knowable from here", and System Health gains a `text-2xl` duration beside two
  # integers plus the gate's own sentence, which runs to about 140 characters.
  test "the health panels do not overflow horizontally on a phone during an outage" do
    session = create_session(status: :running)
    session.update!(metadata: (session.metadata || {}).merge(
      "process_pid" => 4242,
      AgentProcessLiveness::IDENTITY_KEY => {
        "pid" => 4242, "boot_id" => "another-container-boot",
        "pid_namespace" => "pid:[4026532888]", "started_at_ticks" => "778899"
      }
    ))

    # Throughput that stopped, and ready work on a fast lane that has outlived the
    # stall window. One `insert_all` per shape: it requires every row to carry the
    # same keys, and these two differ by `performed_at`/`finished_at`.
    finished = 10.hours.ago
    GoodJob::Job.insert_all([
      { queue_name: "default", job_class: "SlackTriggerPollerJob", created_at: finished - 1.second,
        updated_at: finished, scheduled_at: finished - 1.second, performed_at: finished - 1.second,
        finished_at: finished }
    ])
    GoodJob::Job.insert_all([
      { queue_name: "pollers", job_class: "SlackTriggerPollerJob", created_at: 25.minutes.ago,
        updated_at: 25.minutes.ago, scheduled_at: 25.minutes.ago }
    ])

    visit health_dashboard_path
    assert_text "Nothing is executing"

    assert_no_horizontal_overflow("health dashboard (outage)")

    page.execute_script("document.evaluate(\"//h3[text()='Process Health']\", document, null, 9, null).singleNodeValue.scrollIntoView()")
    page.save_screenshot("tmp/screenshots/health-outage-panels-375.png")
  end

  # The queued job maintenance panel (#335) is a row per (job class, queue) pair,
  # and each row is the shape the skill warns about: an unbreakable 28-character
  # class name on the left, and a three-control cluster on the right — a number
  # field plus two buttons. On a laptop they sit on one line; below `sm:` the row
  # has to stack, or the Discard button is the one that ends up off the edge.
  test "the queued job maintenance panel does not overflow horizontally on a phone" do
    now = Time.current
    GoodJob::Job.insert_all(
      %w[GitHubPullRequestPollerJob OutcomeAnalysisBatchPumpJob AbandonedStatusSummaryForkSweepJob].map do |job_class|
        { queue_name: "pollers", job_class: job_class, created_at: now, updated_at: now, scheduled_at: now }
      end
    )

    visit health_dashboard_path
    assert_text "Queued Job Maintenance"
    assert_text "GitHubPullRequestPollerJob"

    assert_no_horizontal_overflow("health dashboard (queued job maintenance)")

    # Captured as PR evidence — scrolled to the panel, since a viewport screenshot
    # of a page this long otherwise shows only the header.
    page.execute_script("document.evaluate(\"//h3[text()='Queued Job Maintenance']\", document, null, 9, null).singleNodeValue.scrollIntoView()")
    page.save_screenshot("tmp/screenshots/health-queued-job-maintenance-375.png")
  end

  # The auth card grows a second line when the pool is recovering — every account
  # still labelled quota_exceeded while its own newer reading says it can serve.
  # That line is the longest string on the card, so it is the one that would push
  # the card past the edge.
  test "health dashboard auth card does not overflow while the pool is recovering" do
    ClaudeAccount.for_runtime(ClaudeAuthProvider::RUNTIME)
      .update_all(status: ClaudeAccount.statuses[:quota_exceeded])
    ClaudeAccount.for_runtime(ClaudeAuthProvider::RUNTIME).find_each do |account|
      account.quota_snapshots.create!(trigger: "rotation", status_5h: "allowed", status_7d: "allowed",
        utilization_5h: 0.35, reset_5h: 26.minutes.from_now,
        utilization_7d: 0.12, reset_7d: 6.days.from_now)
    end

    visit health_dashboard_path
    assert_text "serviceable on their own readings"

    assert_no_horizontal_overflow("health dashboard (pool recovering)")
  end

  # The retry-budget panel is a seven-row list of counter keys — `session_id_conflict_count`
  # is 25 unbreakable characters — next to a four-up figure grid. Both are the shapes that
  # run off a phone, and the panel renders whether or not any budget has been spent.
  test "the retry budget panel does not overflow horizontally on a phone" do
    create_session(status: :running, metadata: {
      "mcp_retry_count" => 1, "mcp_last_retry_at" => 2.hours.ago.iso8601
    })
    create_session(status: :failed, metadata: {
      "compact_retry_count" => 2, "last_compact_at" => 3.hours.ago.iso8601
    })
    create_session(status: :failed, metadata: {
      "signal_death_retry_count" => 3, "last_signal_death_at" => 90.minutes.ago.iso8601
    })

    visit health_dashboard_path
    assert_text "Retry Budgets"
    # Every declared budget, including the two the surface did not reach until #727.
    RetryBudget.all.each { |budget| assert_text budget.key }

    assert_no_horizontal_overflow("health dashboard (retry budgets)")

    # Captured as PR evidence — scrolled to the panel, since a viewport screenshot
    # of a page this long otherwise shows only the header.
    page.execute_script("document.evaluate(\"//h3[text()='Retry Budgets']\", document, null, 9, null).singleNodeValue.scrollIntoView()")
    page.save_screenshot("tmp/screenshots/health-retry-budgets-375.png")
  end

  # The report has to be stubbed, or this measures the LOADING PLACEHOLDER. That
  # placeholder renders neither status badge and no detail line — the two things
  # that actually make this page wide — so an unstubbed visit was green while the
  # real page put the "Authenticated" pill off the right edge of a phone. Stubbed
  # rather than cached because the test environment's cache is a `:null_store`, so
  # a write to it is silently a no-op.
  test "CLI tools does not overflow horizontally on a phone" do
    CliStatusService.stubs(:cached_report).returns(
      tools: CliStatusService::CLI_TOOLS.transform_values do |config|
        {
          name: config[:name], installed: true, authenticated: true, version: "1.2.3",
          # Pi's is the longest line the page can carry, and it is the realistic
          # one: this is what an operator sees when the image is missing them.
          details: config[:check_details] ? PiExtensions.status_summary : nil,
          install_instructions: config[:install_instructions],
          auth_instructions: config[:auth_instructions],
          auth_method: config[:auth_method], env_var_name: config[:env_var_name]
        }
      end,
      all_authenticated: true, unauthenticated_count: 0, generated_at: Time.current
    )

    visit clis_path
    assert_selector "h1"
    # Both badges present is the precondition: they are the row that overflowed.
    assert_text "Pi Coding Agent"
    assert_text "Authenticated"

    assert_no_horizontal_overflow("CLI tools")

    page.save_screenshot("tmp/screenshots/clis-375.png")
  end

  test "connectors does not overflow horizontally on a phone" do
    visit connectors_path
    assert_selector "h1"

    assert_no_horizontal_overflow("connectors")
  end

  # The strad secrets server, keeping the real server name, the real URL and the
  # real `${STRAD_API_KEY}` its header interpolates. An unresolved `${VAR}` is what
  # makes /connectors render its "Where to set this" block, and that block is the
  # widest thing the page carries: the Secrets Console URL inside it is one
  # 37-character token with no break opportunity. The real names matter — an
  # invented variable name long enough to overflow on its own measures a page
  # nobody has, and reports the overflow against the wrong element.
  MISSING_SECRET_CATALOG = {
    "secrets-service-account" => {
      "title" => "Secrets Service Account",
      "description" => "Strad-hosted secrets MCP server.",
      "type" => "streamable-http",
      "url" => "https://strad.tadasant.com/mcp?servers=secrets",
      "headers" => { "Authorization" => "Bearer ${STRAD_API_KEY}" }
    }
  }.freeze

  # 320px as well as 375px, because the two widths catch different things and the
  # case above passes at 375px either way. The catalog card is `overflow-hidden` —
  # it clips its own rounded corners — so anything wider than it is cut off rather
  # than pushed onto a scrollbar the reader can drag to. A clipped control is the
  # worse of the two overflow failures, and this block exists to say where to go
  # set the missing secret, so its link is the part that must stay reachable.
  test "the missing-secret block's console link stays inside the card on the narrowest phone" do
    AirCatalogService.stubs(:entries_for).returns({})
    AirCatalogService.stubs(:entries_for).with(:mcp).returns(MISSING_SECRET_CATALOG)
    # A chain over an empty environment resolves nothing, whatever the process
    # actually holds. That matters here more than usual: this box IS an agent
    # session, and a session's environment carries every one of Zimmer's secrets,
    # so on the real chain STRAD_API_KEY resolves and the block never renders.
    SecretProviders.stubs(:chain)
      .returns(SecretProviders::Chain.new([ SecretProviders::Env.new({}) ]))
    # Fixture credentials for servers this stubbed catalog does not contain would
    # render as "unclaimed" rows and put their own geometry into the measurement.
    McpOauthCredential.delete_all

    # 375px first, at the width the shared setup establishes: a wrap treatment that
    # buys 320px by introducing overflow at the width the rest of this file measures
    # fails here rather than passing quietly.
    visit connectors_path
    assert_selector "[data-connector-list-sorted]", wait: 30
    assert_selector "[data-secret-console]"
    assert_no_horizontal_overflow("connectors missing-secret block at #{MOBILE_WIDTH}px")

    page.driver.browser.manage.window.resize_to(NARROW_WIDTH, MOBILE_HEIGHT)
    visit connectors_path
    assert_selector "[data-connector-list-sorted]", wait: 30
    assert_selector "[data-secret-console]"
    assert_no_horizontal_overflow("connectors missing-secret block at #{NARROW_WIDTH}px")

    # An absolute path, so the file lands where the name reads. Capybara resolves a
    # relative one against `Capybara.save_path`, which puts it under tmp/capybara/.
    page.save_screenshot(Rails.root.join("tmp/screenshots/connectors-missing-secret-320.png").to_s)
  end

  # The store banner in its widest state: a configured Parameter Store, whose
  # namespace-rename line carries two full `/zimmer/{env}/…/static/` paths and a
  # comma-joined list of the variables still at the old one, plus the held-back
  # line naming a variable the resolver refuses to serve. Those are exactly the
  # unbreakable tokens signature 4 warns about, and none of them exists in the
  # unconfigured banner the test above measures — so without this the line could
  # run off a phone with the suite green.
  test "the secret store banner does not overflow on a phone mid-migration" do
    fake = FakeParameterStore.new
    fake.held_permissions = [
      ParameterStore::Capabilities::RENDER_PARAMETER,
      ParameterStore::Capabilities::READ_SECRET_VALUE
    ]
    fake.seed_secret("MOVED_ALREADY", "1")
    %w[STRAD_API_KEY GH_TOKEN OPENROUTER_API_KEY].each do |variable|
      fake.seed_secret(variable, "value",
        path: ParameterStore::Namespace.legacy_parameter_path(variable))
    end
    # An envelope declaring an encoding this Zimmer does not implement. The banner
    # names it on its own line, and that line is the widest state the banner has.
    fake.seed_secret("SEEDED_BY_A_NEWER_CONSOLE", "value", encoding: "some-future-encoding")
    SecretProviders.stubs(:chain).returns(SecretProviders::Chain.new([ fake.provider ]))

    # The whole page, not the frame endpoint: the banner sits inside the page's
    # own padding, and that is the width the line actually has to fit.
    visit connectors_path
    assert_selector "[data-store-legacy-namespace=remaining]"
    assert_selector "[data-store-undecodable=present]"
    assert_text "STRAD_API_KEY"
    assert_text "SEEDED_BY_A_NEWER_CONSOLE"
    assert_selector "[data-connector-list-sorted]", wait: 30

    assert_no_horizontal_overflow("connectors store banner, mid-migration")

    page.save_screenshot("tmp/screenshots/connectors-secret-store-375.png")

    # And the same page at 320px, which is where a fixed minimum stops fitting at
    # all. The banner is measured inside the page rather than through its own frame
    # endpoint for the reason given above: in the page it has the page's padding to
    # fit, and the frame on its own has the whole viewport.
    #
    # Both widths wait for the connector list to finish resolving. The rows are lazy
    # frames the list controller promotes and then sorts, so without the wait the
    # measurement races them: whichever rows happened to answer are in it and the
    # rest are not, which under-measures silently and varies run to run.
    page.driver.browser.manage.window.resize_to(NARROW_WIDTH, MOBILE_HEIGHT)
    visit connectors_path
    assert_selector "[data-store-legacy-namespace=remaining]"
    assert_selector "[data-store-undecodable=present]"
    assert_selector "[data-connector-list-sorted]", wait: 30
    assert_no_horizontal_overflow("connectors store banner, mid-migration, at #{NARROW_WIDTH}px")
  end

  test "notifications does not overflow horizontally on a phone" do
    visit notifications_path
    assert_selector "h1"

    assert_no_horizontal_overflow("notifications")
  end

  # The Outcomes ledger is the widest table Zimmer ships: eight columns, two
  # action buttons on the right of every row, and titles that are long unbreakable
  # strings. The action buttons being the LAST column is what makes this the exact
  # shape of the original report — a Analyze button that runs off the right edge.
  test "the outcomes ledger, drilldown and stats do not overflow horizontally on a phone" do
    analyzed = create_session(status: :archived, archived_at: 1.day.ago)
    with_agent_root(analyzed, AgentRootsConfig.all.first.name)
    unanalyzed = create_session(title: "Short one", status: :archived, archived_at: 2.days.ago)
    OutcomeAnalyses::Save.call(session: analyzed, root: outcome_tree)
    # A running batch an agent started over MCP: the card's header row then
    # carries status, concurrency, the "via MCP" badge, the starter's link and
    # the Stop button at once — its widest state.
    starter = create_session(title: "Weekly outcomes sweep")
    OutcomeAnalysisBatch.create!(
      filters: { "agent_root" => AgentRootsConfig.all.first.name, "from" => "2026-09-01", "to" => "2026-09-07" },
      concurrency: OutcomeAnalysisBatch::AGENT_MAX_CONCURRENCY, total_count: 12,
      started_via: OutcomeAnalysisBatch::STARTED_VIA_MCP, started_by_session: starter
    )

    visit outcomes_path
    assert_text "Short one"
    assert_selector "span", text: "via MCP"
    assert_selector "a", text: "by session ##{starter.id}"
    assert_selector "button", text: "Stop"
    assert_no_horizontal_overflow("outcomes ledger")
    scroll_to find("span", text: "via MCP"), align: :center
    page.save_screenshot(Rails.root.join("tmp/screenshots/outcomes-mcp-batch-375.png").to_s)
    # The action buttons are the LAST column, so they only stay on screen because
    # the metadata columns collapse below their breakpoints. If those come back at
    # phone width, Analyze goes back off the right edge behind a sideways scroll.
    # Regexes, not strings: the headers are rendered through `uppercase`, so
    # Capybara sees "SESSION". A case-sensitive `assert_no_selector` would pass
    # against a visible "HARNESS" and prove nothing.
    assert_selector "th", text: /session/i
    assert_no_selector "th", text: /harness/i
    assert_no_selector "th", text: /created/i
    assert_selector "button", text: "Analyze", exact_text: true

    visit outcome_path(analyzed.id)
    assert_selector "[data-segment-id]"
    assert_no_horizontal_overflow("outcomes drilldown")

    visit outcomes_stats_path
    assert_selector "h1"
    assert_no_horizontal_overflow("outcome stats")

    assert unanalyzed.reload.archived?
  end

  # The goal-checks tab: three header tabs, the tiles, the reason lists with their
  # sample-id links, and the long-titled "unmet on its own PR" rows.
  test "the outcomes goal-checks view does not overflow horizontally on a phone" do
    pr = "https://github.com/some-very-long-organization-name/an-equally-long-repository-name/pull/12345"
    holder = create_session(status: :needs_input, goal: "open-reviewed-green-pr", custom_metadata: {
      "github_pull_request_urls" => [ pr ],
      "github_pull_request_statuses" => { pr => "open" },
      "github_pull_request_ci_statuses" => { pr => "fail" },
      "github_pull_request_goal_facts" => {
        pr => { "verification_section" => false, "verification_checked_boxes" => 0, "unchecked_boxes" => 2, "labels" => [] }
      }
    })
    with_agent_root(holder, AgentRootsConfig.all.first.name)
    router = create_session(title: "Route the work", status: :archived, archived_at: 1.hour.ago, goal: "open-reviewed-green-pr")
    create_session(title: "Child", status: :archived, archived_at: 1.hour.ago, parent_session_id: router.id,
                   goal: "open-reviewed-green-pr", custom_metadata: {
                     "github_pull_request_urls" => [ pr.sub("12345", "12346") ],
                     "github_pull_request_statuses" => { pr.sub("12345", "12346") => "merged" }
                   })

    visit outcomes_goal_checks_path
    assert_selector "[data-own-pull-request-session='#{holder.id}']"
    assert_selector "[data-verdict='unmet']"
    assert_no_horizontal_overflow("outcomes goal checks")
    page.save_screenshot(Rails.root.join("tmp/screenshots/outcomes-goal-checks-375.png").to_s)

    page.driver.browser.manage.window.resize_to(1400, 900)
    visit outcomes_goal_checks_path
    assert_selector "[data-goal-check-tally]"
    page.save_screenshot(Rails.root.join("tmp/screenshots/outcomes-goal-checks-1400.png").to_s)
  end

  # The Gate Decisions detail page is the longest thing Zimmer renders: 8-12 KB of
  # long-form prose per entry, thick with file paths, branch names and bare URLs
  # in backticks — every one an unbreakable token, and `.prose .inline-code` sets
  # no wrapping rule of its own. The ledger beside it is a table whose last column
  # is an action button, which is the original report's exact shape.
  test "the gate decision ledger and a long entry do not overflow horizontally on a phone" do
    decision = GateDecision.create!(
      gate: GateDecision::PR_MERGE, surface: "zimmer", recorded_via: GateDecision::IMPORT,
      artifact_url: "https://github.com/tadasant/zimmer/pull/781",
      decided_at: Date.current, decision: "hold",
      payload: {
        "title" => LONG_TOKEN_TITLE,
        "ratings" => { "implementation_risk" => "large" },
        "reason" => "Held. `app/services/gate_decisions/payload_view.rb` and " \
                    "`test/system/mobile_horizontal_overflow_test.rb` both changed, and " \
                    "https://github.com/tadasant/zimmer/actions/runs/00000000000/job/00000000000 " \
                    "is the run. " + ("Prose that has to wrap on a phone. " * 30)
      }
    )
    decision.feedbacks.create!(
      verdict: "should-have-merged", note: "See `app/controllers/gate_decisions_controller.rb`.",
      author: users(:tadasant).key, channel: GateDecisionFeedback::WEB_UI, received_at: Date.current
    )

    visit gate_decisions_path
    assert_selector "h1", text: "Gate Decisions"
    assert_no_horizontal_overflow("gate decisions ledger")
    # The Read button is the LAST column, and it only stays reachable because it
    # collapses below sm:. If it comes back at phone width it goes off the right
    # edge behind a sideways scroll inside the table — the original report.
    assert_no_selector "a", text: "Read", exact_text: true
    assert_no_selector "th", text: /surface/i

    visit gate_decisions_path(decision: "hold", artifact_query: "781")
    assert_no_horizontal_overflow("gate decisions ledger with filters applied")

    visit gate_decision_path(decision)
    assert_selector "h2", text: "At a glance"
    assert_no_horizontal_overflow("gate decision detail")
    # Probe 1 cannot see an element clipped by an ancestor, and the prose sits
    # inside several. The long tokens are the whole risk here, so check
    # per-element. Anchors carry the field's position (see PayloadView::Field), so
    # find the section by its heading rather than guessing the id.
    reason_id = find("section h2", text: "Reason").find(:xpath, "..")[:id]
    past_edge = elements_past_right_edge("##{reason_id}")
    assert_empty past_edge,
      "gate prose ends past the #{MOBILE_WIDTH}px viewport:\n  #{past_edge.join("\n  ")}"
    past_edge = elements_past_right_edge("#human-feedback")
    assert_empty past_edge,
      "the feedback section ends past the #{MOBILE_WIDTH}px viewport:\n  #{past_edge.join("\n  ")}"

    page.save_screenshot("tmp/screenshots/proof-gate-decision-detail-375.png")
  end

  # A nested entry indents by a FIXED label column at every level, so four levels
  # of nesting spend it four times and the value at the bottom is a sliver in an
  # otherwise empty card. Geometry, not classes: the rule is "the deepest value
  # still gets most of the width", and any layout that keeps that is fine.
  test "a deeply nested entry does not indent its value into a sliver" do
    decision = GateDecision.create!(
      gate: GateDecision::PR_MERGE, surface: "zimmer", recorded_via: GateDecision::API,
      artifact_url: "https://github.com/tadasant/zimmer/pull/99999",
      decided_at: Date.current, decision: "hold",
      payload: { "deep" => { "a" => { "b" => { "c" => { "d" => "the value at the bottom" } } } } }
    )
    page.driver.browser.manage.window.resize_to(1400, 900)

    visit gate_decision_path(decision)
    # Anchors carry the field's position, so find the section by its heading.
    deep_id = find("section h2", text: "Deep").find(:xpath, "..")[:id]

    section_width = evaluate_script(<<~JS)
      document.querySelector("##{deep_id}").getBoundingClientRect().width
    JS
    value_width = evaluate_script(<<~JS)
      (function () {
        const el = Array.from(document.querySelectorAll("##{deep_id} dd"))
          .find((d) => d.textContent.includes("the value at the bottom") && d.querySelectorAll("dd").length === 0);
        return el ? el.getBoundingClientRect().width : 0;
      })()
    JS

    assert_operator value_width, :>, section_width * 0.5,
      "the deepest value gets #{value_width.round}px of a #{section_width.round}px card — nesting is eating the width"
  end

  # A root Segment with one failed and one successful child — the shape the ledger
  # and the flamegraph both have to render.
  def outcome_tree
    {
      "id" => "S0",
      "trigger" => { "kind" => "New", "source" => "user" },
      "goal" => { "text" => LONG_TOKEN_TITLE, "kind" => "Action" },
      "outcome" => { "kind" => "Success", "explanation" => "Landed after one failed patch." },
      "meta" => {},
      "children" => [
        { "id" => "S0.0", "trigger" => { "kind" => "New", "source" => "agent" },
          "goal" => { "text" => "Patch the state machine", "kind" => "Action" },
          "outcome" => { "kind" => "Failure", "explanation" => "Patch did not compile; reverted." },
          "meta" => {}, "children" => [] },
        { "id" => "S0.1", "trigger" => { "kind" => "Correction", "source" => "user" },
          "goal" => { "text" => "Read the failing spec first", "kind" => "Plan" },
          "outcome" => { "kind" => "Success", "explanation" => "Found the missing guard." },
          "meta" => {}, "children" => [] }
      ]
    }
  end

  # The Ranked view is the operator's queue screen, and the densest list Zimmer
  # renders: a drag handle, an editable rank, a status pill, an unbreakable title
  # and an actions menu, on one row, forty times over. Its "⋮" menu is absolutely
  # positioned and its rows sit near the right edge, so Probe 1 alone would wave
  # the menu through — hence the per-element pass over the opened menu too.
  test "the ranked queue and its row menus stay within the viewport on a phone" do
    queued = Session.create!(
      title: LONG_TOKEN_TITLE, prompt: "Investigate the failure and land a fix.",
      status: :waiting, git_root: "https://github.com/test/repo.git",
      scheduling_class: SessionGenesis::SPOT, precedence: 123_456
    )
    top = with_agent_root(
      Session.create!(
        title: "Ship the hotfix", prompt: "x", status: :running,
        git_root: "https://github.com/test/repo.git",
        scheduling_class: SessionGenesis::PRIORITY, precedence: 0
      ),
      "zimmer-orchestrator"
    )

    visit root_path(view: SessionsController::VIEW_MODE_RANKED)
    assert_selector "#ranked_row_#{queued.id}"

    scroll_into_center(find("#ranked_sessions"))
    page.save_screenshot("tmp/screenshots/proof-ranked-queue-375.png")

    assert_no_horizontal_overflow("ranked queue")
    past_edge = elements_past_right_edge("#ranked_sessions")
    assert_empty past_edge,
      "ranked rows end past the #{MOBILE_WIDTH}px viewport, out of reach:\n  #{past_edge.join("\n  ")}"

    # A phone wraps the title instead of truncating it, so the unbreakable token
    # is readable rather than cut off mid-word.
    assert_title_not_clipped(find("#ranked_row_#{queued.id} a", text: LONG_TOKEN_TITLE), "a ranked row title")

    # The row's only control is the menu, and it has to be a thumb-sized target.
    kebab = find("#ranked_row_#{top.id} button[aria-label='More actions for session #{top.id}']")
    assert kebab.native.size.height >= 36, "the ⋮ target is only #{kebab.native.size.height}px tall"
    kebab.click
    assert_button "Demote to spot"
    page.save_screenshot("tmp/screenshots/proof-ranked-row-menu-375.png")

    assert_no_horizontal_overflow("ranked queue with a row menu open")
    past_edge = elements_past_right_edge("#ranked_sessions")
    assert_empty past_edge,
      "an open row menu ends past the #{MOBILE_WIDTH}px viewport:\n  #{past_edge.join("\n  ")}"

    # A row that ARRIVED over the stream has to be as narrow as one the server
    # rendered — it is built from the same partial, but it is inserted by
    # JavaScript into a list the server never sized for it, and the operator
    # reading this screen on a phone is the person who would find out otherwise.
    # Escape closes the menu through its own keydown handler. A click on the body
    # lands at the viewport's centre, which on a phone is inside the open menu —
    # on its Trash, in CI — and a trashed row is not the page this is measuring.
    find("body").send_keys(:escape)
    assert_no_button "Demote to spot"
    arrival = Session.create!(
      title: LONG_TOKEN_TITLE, prompt: "x", status: :running,
      git_root: "https://github.com/test/repo.git",
      scheduling_class: SessionGenesis::SPOT, precedence: 654_321
    )
    assert_selector "#ranked_row_#{arrival.id}", wait: 5
    page.save_screenshot("tmp/screenshots/proof-ranked-live-insert-375.png")

    assert_no_horizontal_overflow("ranked queue after a row arrived over the stream")
    past_edge = elements_past_right_edge("#ranked_sessions")
    assert_empty past_edge,
      "a row inserted by a broadcast ends past the #{MOBILE_WIDTH}px viewport:\n  #{past_edge.join("\n  ")}"
    assert_title_not_clipped(find("#ranked_row_#{arrival.id} a", text: LONG_TOKEN_TITLE),
      "a live-inserted ranked row title")

    # And the laptop keeps the single-line row it had: rank, status, title, root.
    page.driver.browser.manage.window.resize_to(1400, 900)
    visit root_path(view: SessionsController::VIEW_MODE_RANKED)
    assert_selector "#ranked_row_#{queued.id}"

    assert_empty elements_past_right_edge("#ranked_sessions"),
      "ranked rows end past the 1400px viewport"
    # The laptop's row is still one line with a truncated title — the phone layout
    # is `max-sm:` only, so a fix for the phone cannot have restyled the desktop.
    assert_equal "nowrap", page.evaluate_script(
      "getComputedStyle(document.querySelector(#{"#ranked_row_#{queued.id} a".to_json})).whiteSpace"
    ), "the desktop row should still truncate its title on one line"
    page.save_screenshot("tmp/screenshots/proof-ranked-queue-1400.png")
  end

  # A card footer is one wrapping flex row: the PR button on the left, the actions
  # (overflow menu, Trash, View) pushed right. Nothing overflows when it wraps -- the
  # row just becomes two rows and the card grows a line, which is what "the buttons
  # stack" looks like on a phone. Neither probe above can see that, so it gets its own
  # geometry assertion: the PR button shares a line with the first action button.
  #
  # This is a guard on the phone-width budget rather than a regression pin. What the
  # button's label may contain is pinned in test/system/github_pr_tracking_test.rb;
  # this holds the line if some future addition to the footer spends the slack.
  test "a session card's PR button shares the footer's line with the action buttons on a phone" do
    url = "https://github.com/owner/repo/pull/603"
    session = create_session(status: :needs_input)
    session.update!(custom_metadata: {
      "github_pull_request_urls" => [ url ],
      "github_pull_request_statuses" => { url => "open" },
      "github_pull_request_ci_statuses" => { url => "pass" }
    })

    # The card footer lives in the flat sort views; the default board renders it in its categories.
    visit root_path(view: SessionsController::VIEW_MODE_CREATED_DESC)
    assert_selector "a[href='#{url}']"

    assert_no_horizontal_overflow("sessions index with a PR button")

    # Measured against the first action button, not against the action group as a
    # whole: that group wraps internally too, and a group whose own second row
    # dragged its centre down would fail this while the PR button sat exactly where
    # it belongs -- blaming the PR button for someone else's wrap.
    overlap = page.evaluate_script(<<~JS)
      (function () {
        const link = document.querySelector("a[href='#{url}']");
        const row = link.closest("div.justify-between");
        if (!row) return "no footer row: the card markup this test reads has moved";
        if (row.children.length !== 2) {
          return "expected the footer row to hold 2 groups, found " + row.children.length;
        }
        const first = row.children[1].firstElementChild;
        if (!first) return "the action group is empty";
        const a = link.getBoundingClientRect(), b = first.getBoundingClientRect();
        return a.bottom > b.top && a.top < b.bottom;
      })()
    JS

    assert_equal true, overlap,
      "the PR button did not share the footer's line with the first action button " \
      "at #{MOBILE_WIDTH}px (#{overlap})"
  end

  # Same budget, the multi-PR variant -- the one that spends it. A link plus a
  # dropdown chevron costs 126px, and next to the ⋮ / Trash / View group's 180px
  # that needs 314px of a 288px row, so the footer wrapped and the card grew a
  # line (#607).
  #
  # Measured at both widths the grid's `minmax(320px, 400px)` track produces at the
  # narrow end. 343px is what a 375px phone lands on. 320px is the track's floor,
  # and it is what a narrower phone gets: the track never goes below its 320px
  # minimum, so a grid container under 320px still lays out a 320px card (and
  # centres it, overflowing). Both are below `sm:`, so the card body is `px-4` and
  # the row is the card less 32px.
  #
  # The track is pinned rather than inferred from the viewport because Selenium
  # sizes the window, not the viewport, and the arithmetic from one to the other is
  # not this test's subject.
  #
  # The assertion is that the row is one line tall -- exactly as tall as its tallest
  # group -- rather than that two particular buttons overlap: a footer that wraps is
  # a row twice its content's height, and that reads the same however the groups are
  # later rearranged.
  test "a session card's multi-PR button shares the footer's line with the action buttons at both narrow card widths" do
    urls = [ "https://github.com/owner/repo/pull/603", "https://github.com/owner/repo/pull/607" ]
    session = create_session(status: :needs_input)
    session.update!(custom_metadata: {
      "github_pull_request_urls" => urls,
      "github_pull_request_statuses" => { urls[0] => "merged", urls[1] => "open" },
      "github_pull_request_ci_statuses" => { urls[1] => "pass" }
    })

    # The card footer lives in the flat sort views; the default board renders it in its categories.
    visit root_path(view: SessionsController::VIEW_MODE_CREATED_DESC)
    assert_selector "[data-controller='dropdown'] button[title^='View all PRs']"

    assert_no_horizontal_overflow("sessions index with a multi-PR button")

    [ 343, 320 ].each do |card_width|
      page.execute_script(<<~JS)
        document.querySelectorAll(".category-grid").forEach((grid) => {
          grid.style.gridTemplateColumns = "#{card_width}px";
        });
      JS

      row = page.evaluate_script(<<~JS)
        (function () {
          const trigger = document.querySelector("[data-controller='dropdown'] button[title^='View all PRs']");
          const row = trigger.closest("div.justify-between");
          if (!row) return "no footer row: the card markup this test reads has moved";
          if (row.children.length !== 2) {
            return "expected the footer row to hold 2 groups, found " + row.children.length;
          }
          const groups = Array.from(row.children).map((g) => g.getBoundingClientRect());
          return {
            height: Math.round(row.getBoundingClientRect().height),
            line: Math.round(Math.max(...groups.map((g) => g.height))),
            width: Math.round(row.getBoundingClientRect().width),
            groups: groups.map((g) => Math.round(g.width)).join(" + ")
          };
        })()
      JS

      assert_kind_of Hash, row, "could not measure the footer row at a #{card_width}px card (#{row})"
      assert_equal row["line"], row["height"],
        "the footer wrapped onto a second line at a #{card_width}px card: the row is " \
        "#{row['height']}px tall where one line is #{row['line']}px, fitting " \
        "#{row['groups']} into #{row['width']}px"
    end
  end

  # The Issues page is the widest thing Zimmer renders on a phone: two tables whose
  # last column is a control, a chart with its own axes, and issue titles that are
  # nothing but unbreakable tokens. GitHub is stubbed rather than fetched — the
  # invariant under test is geometry, and a test that shells out to `gh` measures
  # whatever GitHub happened to return.
  test "the issues page does not overflow horizontally on a phone" do
    item = WorkBacklogItem.create!(
      key: "zimmer#498", issue_url: "https://github.com/tadasant/zimmer/issues/498",
      repo: "tadasant/zimmer", surface: "zimmer", title: LONG_TOKEN_TITLE, kind: "tech-debt",
      scope_direction: "convergent", estimated_cost: "small", gate_verdict: "auto-proceed",
      decided_at: Date.current, added_at: Time.current, added_by: "issue-work-gate",
      added_via: WorkBacklogItem::IMPORT, precedence: 6000, status: WorkBacklogItem::QUEUED,
      payload: { "gate_session" => "https://zimmer.tadasant.com/sessions/9999" }
    )
    running = create_session(title: "Implement zimmer#499 (#{LONG_TOKEN_TITLE})")
    WorkBacklogItem.create!(
      key: "zimmer#499", issue_url: "https://github.com/tadasant/zimmer/issues/499",
      repo: "tadasant/zimmer", surface: "zimmer", title: LONG_TOKEN_TITLE, kind: "bug",
      scope_direction: "divergent", estimated_cost: "medium", gate_verdict: "auto-proceed",
      decided_at: Date.current, added_at: Time.current, added_by: "issue-work-gate",
      added_via: WorkBacklogItem::IMPORT, precedence: 3000, status: WorkBacklogItem::STARTED,
      started_session: running, started_at: Time.current, payload: {}
    )
    # The other two started-item sections. Without a row apiece their tables render
    # empty, and the widest thing on this page — a started row whose title is one
    # unbreakable token — would be measured in only one of the three.
    WorkBacklogItem.create!(
      key: "zimmer#500", issue_url: "https://github.com/tadasant/zimmer/issues/500",
      repo: "tadasant/zimmer", surface: "zimmer", title: LONG_TOKEN_TITLE, kind: "bug",
      scope_direction: "convergent", estimated_cost: "small", gate_verdict: "auto-proceed",
      decided_at: Date.current, added_at: Time.current, added_by: "issue-work-gate",
      added_via: WorkBacklogItem::IMPORT, precedence: 3000, status: WorkBacklogItem::STARTED,
      started_session: create_session(title: "Implement zimmer#500 (parked)", status: :needs_input),
      started_at: 20.hours.ago, payload: {}
    )
    WorkBacklogItem.create!(
      key: "zimmer#501", issue_url: "https://github.com/tadasant/zimmer/issues/501",
      repo: "tadasant/zimmer", surface: "zimmer", title: LONG_TOKEN_TITLE, kind: "bug",
      scope_direction: "convergent", estimated_cost: "small", gate_verdict: "auto-proceed",
      decided_at: Date.current, added_at: Time.current, added_by: "issue-work-gate",
      added_via: WorkBacklogItem::IMPORT, precedence: 3000, status: WorkBacklogItem::STARTED,
      started_session: create_session(title: "Implement zimmer#501 (finished)", status: :archived),
      started_at: 6.hours.ago, payload: {}
    )
    # A stranded row and a held one, which carry Hold and Remove on a line under
    # the row.
    stranded, held = [ 502, 503 ].map do |number|
      ended = create_session(title: "Implement zimmer##{number} (stranded)", status: :archived)
      ended.update!(archived_at: 9.days.ago)
      WorkBacklogItem.create!(
        key: "zimmer##{number}", issue_url: "https://github.com/tadasant/zimmer/issues/#{number}",
        repo: "tadasant/zimmer", surface: "zimmer", title: LONG_TOKEN_TITLE, kind: "bug",
        scope_direction: "convergent", estimated_cost: "small", gate_verdict: "auto-proceed",
        decided_at: Date.current, added_at: Time.current, added_by: "issue-work-gate",
        added_via: WorkBacklogItem::IMPORT, precedence: 3000, status: WorkBacklogItem::STARTED,
        started_session: ended, started_at: 10.days.ago, payload: {},
        liveness_state: WorkBacklogItem::LIVENESS_PR_MERGED_ISSUE_OPEN, liveness_checked_at: 1.hour.ago
      )
    end
    held.hold_for_decision!(reason: "Keep it or drop it: #{LONG_TOKEN_TITLE}", by: "human")

    snapshot = Issues::GithubSnapshot::Snapshot.new(
      fetched_at: Time.current, errors: {},
      issues: [
        github_issue(number: 498, title: LONG_TOKEN_TITLE, labels: [ "convergent", "agent-filed", "brittle-assumption" ]),
        github_issue(number: 4242, title: LONG_TOKEN_TITLE,
                     labels: [ Issues::Board::HOLD_LABEL, "needs human", "agent-filed" ]),
        github_issue(number: 4243, title: "Short one", created_at: 60.days.ago),
        github_issue(number: 4244, title: LONG_TOKEN_TITLE, state: "closed",
                     created_at: 60.days.ago, closed_at: 5.days.ago)
      ]
    )

    Issues::GithubSnapshot.stub(:fetch, ->(**) { snapshot }) do
      visit issues_path
      assert_selector "h1", text: "Issues"
      assert_text LONG_TOKEN_TITLE
      # All three started-item sections have to be on screen for the measurement
      # below to cover them.
      assert_selector "h2", text: /In flight/
      assert_selector "h2", text: /Parked on a person/
      assert_selector "h2", text: /Finished recently/
      assert_no_horizontal_overflow("issues page")

      # The queue row's four human-only controls are the last column and the whole
      # point of the page. Each has to be REACHABLE, not merely un-clipped — a
      # control behind a sideways scroll inside the table is the original report's
      # exact shape. Pin and Remove each pair an input with a submit, and side by
      # side those two pairs set the column's min-content width, which a table
      # cannot shrink below; `issues/_pin` and `issues/_remove` stack them below
      # `sm:` for exactly this assertion.
      {
        "Promote" => "form[action*='/promote'] button",
        "Pin" => "form[action*='/pin'] input[type=submit]",
        "precedence field" => "input[name=precedence]",
        "Remove" => "form[action*='/remove'] input[type=submit]",
        "reason field" => "input[name=reason]"
      }.each do |label, selector|
        right = page.evaluate_script(<<~JS)
          (function () {
            const b = document.querySelector("#{selector}");
            return b ? Math.round(b.getBoundingClientRect().right) : null;
          })()
        JS
        assert right, "the queue rendered no #{label} to measure"
        assert_operator right, :<=, MOBILE_WIDTH,
          "the #{label} ends #{right - MOBILE_WIDTH}px past the #{MOBILE_WIDTH}px viewport"
      end

      # The same for the two sections of rows that left the queue.
      {
        "stranded Hold" => "form[action*='/#{stranded.id}/hold'] input[type=submit]",
        "stranded Remove" => "form[action*='/#{stranded.id}/remove'] input[type=submit]",
        "held Remove" => "form[action*='/#{held.id}/remove'] input[type=submit]"
      }.each do |label, selector|
        right = page.evaluate_script("Math.round(document.querySelector(#{selector.to_json}).getBoundingClientRect().right)")
        assert_operator right, :<=, MOBILE_WIDTH,
          "the #{label} ends #{right - MOBILE_WIDTH}px past the #{MOBILE_WIDTH}px viewport"
      end

      # A pinned row swaps the precedence field for Unpin, which is a different
      # control in the same column — measured too, or the swap could reintroduce
      # the overflow the stack above fixed.
      item.update!(pinned: true, precedence: 6500)
      visit issues_path
      assert_no_horizontal_overflow("issues page with a pinned row")
      unpin_right = page.evaluate_script(<<~JS)
        (function () {
          const b = document.querySelector("form[action*='/pin'] button");
          return b ? Math.round(b.getBoundingClientRect().right) : null;
        })()
      JS
      assert unpin_right, "a pinned row rendered no Unpin button to measure"
      assert_operator unpin_right, :<=, MOBILE_WIDTH,
        "the Unpin button ends #{unpin_right - MOBILE_WIDTH}px past the #{MOBILE_WIDTH}px viewport"
      item.update!(pinned: false, precedence: 6000)
      visit issues_path

      # Every chart control, at the widest window and the segmentation that puts
      # the most series on screen.
      visit issues_path(window: 180, segment: "label")
      assert_no_horizontal_overflow("issues page, 180-day chart segmented by label")

      visit issues_path(repo: "tadasant/zimmer", scope_direction: "convergent", kind: "tech-debt")
      assert_no_horizontal_overflow("issues page with filters applied")

      # The laptop has to keep working too. Checked here rather than in the
      # desktop test below, because that one visits its pages unstubbed and this
      # page would reach for GitHub.
      page.driver.browser.manage.window.resize_to(1400, 900)
      visit issues_path
      doc_overflow, = overflow_report
      assert doc_overflow <= 0, "the issues page scrolls sideways at 1400px (#{doc_overflow}px too wide)"
    end
  end

  # The desktop layout has to keep working: these same pages are read on a laptop,
  # and `flex-wrap` / stacked-on-mobile fixes are exactly the kind of change that
  # silently reflows a wide screen.
  test "fixed pages still lay out without overflow at desktop width" do
    create_session
    trigger = create_trigger
    page.driver.browser.manage.window.resize_to(1400, 900)

    # root_path asks for every status for the same reason the phone-width test does:
    # the session seeded above is `waiting`, and the dashboard's default filter is
    # `needs_input` alone — so a bare "/" would measure a dashboard with none of
    # this test's long-token fixture on it.
    [ root_path(every_status_params), new_session_path, settings_path, triggers_path, trigger_path(trigger),
      inference_path, health_dashboard_path, clis_path, connectors_path,
      notifications_path, outcomes_path, outcomes_stats_path, gate_decisions_path ].each do |path|
      visit path
      doc_overflow, = overflow_report
      assert doc_overflow <= 0, "#{path} scrolls sideways at 1400px (#{doc_overflow}px too wide)"
    end
  end

  def with_env(values)
    original = values.keys.to_h { |key| [ key, ENV[key] ] }
    values.each { |key, value| ENV[key] = value }
    yield
  ensure
    original.each { |key, value| ENV[key] = value }
  end

  # One button more in the row above the thread, and the longest label in it.
  test "an ended conversation offering to go back does not overflow on a phone" do
    stub_live_root
    stub_live_key
    ended = create_live_conversation(status: LiveConversation::ENDED, ended_at: 1.hour.ago)
    ended.turns.create!(role: "user", source: "typed", content: "Is the flaky poller test still failing on main?")
    create_live_conversation

    visit live_conversation_path(ended)

    assert_button "Go back to this conversation"
    assert_selector "[data-live-moved]"
    assert_no_horizontal_overflow("live ended thread")
  end

  test "Live settings and a voice thread carrying a settings change do not overflow on a phone" do
    stub_live_root
    stub_live_key
    conversation = create_live_conversation(mode: "voice")
    LiveConversations::SettingsUpdate.call(
      { "voice_model" => "gpt-realtime-2.1", "voice_speed" => 1.3,
        "guidance" => "Keep answers under two sentences. Never read https://zimmer.tadasant.com/sessions/25063?with=a_very_long_unbroken_query_string aloud." },
      actor: LiveConversations::SettingsUpdate::Actor.human("the settings page")
    )
    LiveConversations::ToolBridge.new(conversation).execute(
      "update_live_settings", { voice_speed: 1.45, append_guidance: "Talk faster by default." }.to_json, call_id: "c1"
    )

    visit live_settings_path
    assert_selector "[data-live-setting-field=voice_speed]"
    assert_no_horizontal_overflow("live settings")
    page.save_screenshot(Rails.root.join("tmp/screenshots/live-settings-375.png").to_s)

    # The badges follow the select before anything is saved, and the longest note
    # on the page is the one Semantic draws.
    within("[data-live-setting-field=voice_vad_threshold]") do
      assert_text "no effect"
      assert_no_text "applies"
    end
    select "Silence — answers after a fixed pause", from: "live_setting_voice_turn_detection"
    within("[data-live-setting-field=voice_vad_threshold]") do
      assert_text "applies"
      assert_no_text "no effect"
    end
    within("[data-live-setting-field=voice_vad_eagerness]") do
      assert_text "no effect"
      assert_no_text "applies"
    end
    assert_text "Eagerness (semantic) has no effect under Silence turn detection"
    assert_no_horizontal_overflow("live settings under Silence")

    visit live_conversation_path(conversation)
    assert_selector "[data-live-settings-change]"
    assert_no_horizontal_overflow("live conversation with a settings change")
    page.save_screenshot(Rails.root.join("tmp/screenshots/live-thread-375.png").to_s)

    visit live_path
    assert_selector "a[data-live-settings-link]"
    assert_no_horizontal_overflow("live overview")
  end

  # The thread's Scratchpad panel, opened, and the page that edits it, each with a
  # note holding an unbreakable token.
  test "the Live Mode scratchpad panel and its edit page do not overflow on a phone" do
    stub_live_root
    stub_live_key
    conversation = create_live_conversation
    pad = LiveConversations::Scratchpad.new(conversation, written_by: "assistant")
    pad.add("Session 1234 can't merge until the API ships; don't bring it up again unless asked.")
    pad.add("Never read https://zimmer.tadasant.com/sessions/25063?with=a_very_long_unbroken_query_string aloud.")
    LiveConversations::Scratchpad.new(conversation, written_by: "person").add("The docs PR is on hold until Monday.")

    visit live_conversation_path(conversation)
    find("[data-live-scratchpad] summary").click
    assert_link "Edit notes"
    assert_no_horizontal_overflow("live scratchpad panel")
    page.save_screenshot(Rails.root.join("tmp/screenshots/live-scratchpad-panel-375.png").to_s)

    click_link "Edit notes"
    assert_selector "[data-live-scratchpad-entry]", count: 3
    assert_button "Remove", count: 3
    assert_no_horizontal_overflow("live scratchpad edit page")
    page.save_screenshot(Rails.root.join("tmp/screenshots/live-scratchpad-edit-375.png").to_s)

    fill_in "scratchpad_new", with: "Driving until 6pm; keep it short."
    click_button "Add"
    assert_text "Note added."
    assert_selector "[data-live-scratchpad-entry]", count: 4
    page.save_screenshot(Rails.root.join("tmp/screenshots/live-scratchpad-added-375.png").to_s)

    # Remove submits a form outside the note's own, through the button's `form` attribute.
    within("[data-live-scratchpad-entry='#{conversation.scratchpad_entries.first.id}']") { click_button "Remove" }
    assert_text "Note removed."
    assert_selector "[data-live-scratchpad-entry]", count: 3
    assert_no_text "Session 1234 can't merge until the API ships"
  end

  # The page a Quick Router start opens on (app/javascript/lib/session_starts.js),
  # with the longest state it draws: a refusal, with its two buttons.
  test "the starting page does not overflow horizontally on a phone" do
    visit starting_sessions_path
    assert_selector "[data-controller='session-start']"
    page.execute_script(<<~JS)
      const page = document.querySelector("[data-controller='session-start']")
      page.querySelector("[data-session-start-target='nothing']").classList.add("hidden")
      page.querySelector("[data-session-start-target='prompt']").textContent = "Investigate the flaky test_session_state_machine_transitions_from_waiting_to_running and land a fix"
      page.querySelector("[data-session-start-target='failed']").classList.remove("hidden")
      page.querySelector("[data-session-start-target='error']").textContent = "The server answered 503. Router agent root not configured: zimmer-orchestrator-with-a-long-name"
    JS
    assert_text "The session did not start."

    assert_no_horizontal_overflow("starting page")
    page.save_screenshot(Rails.root.join("tmp", "capybara", "proof-starting-page-375.png"))
  end
end
