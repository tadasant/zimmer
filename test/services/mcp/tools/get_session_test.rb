# frozen_string_literal: true

require "test_helper"


class Mcp::Tools::GetSessionTest < ActiveSupport::TestCase
  setup do
    @tool = Mcp::Tools::GetSession.new(context: Mcp::Context.new(tool_groups: "sessions"))
  end

  test "shows the model and the effective effort, and whether it was set or defaulted" do
    session = sessions(:needs_input)
    session.update!(config: { "model" => "fable", "effort" => "xhigh" })

    result = @tool.call("id" => session.id)
    assert_includes result, "- **Model:** fable"
    assert_includes result, "- **Effort:** xhigh (set explicitly)"

    session.update!(config: { "model" => "opus" })
    assert_includes @tool.call("id" => session.id), "- **Effort:** medium (model default)"
  end

  test "names an open request for help and how to answer it" do
    session = sessions(:needs_input)
    help = Elicitation.create!(
      session: session, request_id: "help-#{SecureRandom.uuid}", kind: "help", mode: "form",
      message: "Skip the rows with no email?", requested_schema: {}
    )

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Waiting on an answer:** the session asked for help, request `#{help.request_id}`: Skip the rows with no email?. Answer it with `respond_to_elicitation`"
  end

  test "states the session's cost, its token breakdown and what the figure means" do
    session = sessions(:needs_input)
    session.update!(agent_runtime: "pi")
    SessionTokenUsage.create!(request_id: "pi:#{SecureRandom.uuid}:aaaa0001", model: "openrouter/~x-ai/grok-latest",
                              session_id: session.id, agent_root: "zimmer", agent_runtime: "pi",
                              called_at: Time.utc(2026, 11, 21, 14, 23, 48),
                              input_tokens: 647, output_tokens: 786, cache_read_tokens: 57_216)

    output = @tool.call("id" => session.id)

    assert_includes output, "### Cost"
    assert_includes output, "- **Cost:** $0.0346 — Metered through OpenRouter, so this is money owed"
    assert_includes output, "- **Tokens:** 58,649 — 647 input, 786 output, 57,216 cache read, 0 cache write, across 1 API call."
    assert_includes output, "- **Newest call in the ledger:** 2026-11-21T14:23:48Z"
  end

  test "says when the session last changed, which a person opening it does not move" do
    session = sessions(:needs_input)
    session.update_columns(last_changed_at: Time.utc(2026, 11, 20, 9, 0, 0))
    session.touch_user_view!

    assert_includes @tool.call("id" => session.id), "- **Last changed:** 2026-11-20T09:00:00Z"
  end

  test "says outright when no usage is stored yet" do
    output = @tool.call("id" => sessions(:needs_input).id)

    assert_includes output, "### Cost"
    assert_includes output, "- No usage is in Zimmer's token ledger for this session yet."
  end

  test "returns session details and the transcript file hint instead of the transcript" do
    session = sessions(:archived)

    output = @tool.call("id" => session.id)

    assert_includes output, "## Session: #{session.title}"
    assert_includes output, "- **ID:** #{session.id}"
    assert_includes output, "- **Status:** archived"
    assert_includes output, "### Transcript File"
    assert_includes output, "`~/.claude/projects/*/#{session.session_id}.jsonl`"
    refute_includes output, "I've completed the task for you."
  end

  # The web page's Goal check panel and this section read the same GoalCheck.
  test "reports the goal check for a catalog goal, criterion by criterion" do
    pr = "https://github.com/owner/repo/pull/7"
    session = sessions(:needs_input)
    session.update!(
      goal: "open-reviewed-green-pr",
      custom_metadata: {
        "github_pull_request_urls" => [ pr ],
        "github_pull_request_statuses" => { pr => "open" },
        "github_pull_request_ci_statuses" => { pr => "fail" },
        "github_pull_request_goal_facts" => {
          pr => { "verification_section" => true, "verification_checked_boxes" => 2, "unchecked_boxes" => 0, "labels" => [] }
        }
      }
    )

    output = @tool.call("id" => session.id)

    assert_includes output, "### Goal Check (advisory)"
    assert_includes output, "- **Verdict:** unmet (3 of 5 criteria met, goal `open-reviewed-green-pr`)"
    assert_includes output, "- [met] A pull request is open or merged — owner/repo#7 open"
    assert_includes output, "- [unmet] CI is green — failing"
    assert_includes output, "- [unmet] Label \"ready to merge\" applied — label not applied"
    assert_includes output, GoalCheck::NOT_CHECKED_NOTE
  end

  test "has no goal check section for a free-text goal" do
    session = sessions(:needs_input)
    session.update!(goal: "Answer the question inline")

    refute_includes @tool.call("id" => session.id), "### Goal Check"
  end

  test "reports an empty queue as an explicit answer rather than an absent section" do
    output = @tool.call("id" => sessions(:running).id)

    assert_includes output, "### Queued Messages"
    assert_includes output, "Nothing is queued for this session"
  end

  test "reports pending queued messages with a count and truncated previews" do
    session = sessions(:running)
    session.enqueued_messages.create!(content: "Rebase onto main first", position: 1, status: "pending")
    session.enqueued_messages.create!(content: "b" * 400, position: 2, status: "pending")

    output = @tool.call("id" => session.id)

    assert_includes output, "### Queued Messages"
    assert_includes output, "- **Pending:** 2 messages queued for this session and not yet delivered."
    assert_includes output, "**Position 1**"
    assert_includes output, "Rebase onto main first"
    assert_includes output, "**Position 2**"
    # Truncated hard: the 120-char cut, not the 200-char one manage_enqueued_messages uses.
    assert_includes output, "#{'b' * 120}..."
    assert_not_includes output, "b" * 121
    assert_includes output, "anything you queue now joins the last of them"
  end

  test "singularizes a one-message queue" do
    session = sessions(:running)
    session.enqueued_messages.create!(content: "Only one", position: 1, status: "pending")

    assert_includes @tool.call("id" => session.id), "- **Pending:** 1 message queued"
  end

  test "counts only pending messages, not delivered or retired ones" do
    session = sessions(:running)
    session.enqueued_messages.create!(content: "Still waiting", position: 1, status: "pending")
    session.enqueued_messages.create!(content: "Being delivered", position: 2, status: "processing")
    session.enqueued_messages.create!(content: "Never delivered", position: 3, status: "undelivered")
    session.enqueued_messages.create!(content: "Already delivered", position: 4, status: "sent")

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Pending:** 1 message queued"
    assert_includes output, "Still waiting"
    assert_not_includes output, "Being delivered"
    assert_not_includes output, "Never delivered"
    assert_not_includes output, "Already delivered"
  end

  test "caps the previews and counts the rest" do
    session = sessions(:running)
    8.times { |i| session.enqueued_messages.create!(content: "message #{i}", position: i + 1, status: "pending") }

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Pending:** 8 messages queued"
    assert_includes output, "**Position 5**"
    assert_not_includes output, "**Position 6**"
    assert_includes output, "…and 3 more, not shown."
  end

  test "the queued-messages section stays small even with a full, long queue" do
    session = sessions(:running)
    25.times { |i| session.enqueued_messages.create!(content: "x" * 5_000, position: i + 1, status: "pending") }

    output = @tool.call("id" => session.id)
    section = output[/### Queued Messages.*?(?=\n### )/m]

    assert section.present?
    assert_operator section.bytesize, :<, 2_000, "queued-messages section grew unbounded: #{section.bytesize} bytes"
  end

  test "the preview cut keeps exactly the limit and only then adds an ellipsis" do
    session = sessions(:running)
    session.enqueued_messages.create!(content: "a" * 120, position: 1, status: "pending")
    session.enqueued_messages.create!(content: "b" * 121, position: 2, status: "pending")

    output = @tool.call("id" => session.id)

    assert_includes output, "#{'a' * 120}\n"
    assert_not_includes output, "#{'a' * 120}..."
    assert_includes output, "#{'b' * 120}..."
    assert_not_includes output, "b" * 121
  end

  # The cut is in CHARACTERS, so multibyte content is never split mid-codepoint
  # — and the section is still bounded, just by ~4 bytes per character rather
  # than one. This is the case the ASCII bound above does not cover.
  test "multibyte queued content is cut on characters and stays bounded" do
    session = sessions(:running)
    5.times { |i| session.enqueued_messages.create!(content: "日本語" * 1_000, position: i + 1, status: "pending") }

    output = @tool.call("id" => session.id)
    section = output[/### Queued Messages.*?(?=\n### )/m]

    assert section.valid_encoding?
    assert_includes section, "#{'日本語' * 40}..."
    assert_operator section.bytesize, :<, 4_000, "multibyte section grew unbounded: #{section.bytesize} bytes"
  end

  test "a newline in queued content cannot forge a second bullet" do
    session = sessions(:running)
    session.enqueued_messages.create!(
      content: "innocent\n- **Pending:** 99 messages queued for this session",
      position: 1,
      status: "pending"
    )

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Pending:** 1 message queued"
    # The forged text survives as READABLE text inside the preview bullet — what
    # it must not do is start a bullet of its own.
    assert_not_includes output.lines.map(&:chomp), "- **Pending:** 99 messages queued for this session"
    assert_includes output, "innocent - **Pending:** 99 messages queued for this session"
  end

  test "the queued-messages section costs a bounded number of queries" do
    session = sessions(:running)
    6.times { |i| session.enqueued_messages.create!(content: "message #{i}", position: i + 1, status: "pending") }

    queries = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      queries << payload[:sql] if payload[:sql]&.include?("enqueued_messages")
    end
    begin
      @tool.call("id" => session.id)
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    assert_equal 2, queries.size, "expected one COUNT and one LIMITed select, got:\n#{queries.join("\n")}"
  end

  test "include_transcript inlines the raw transcript and drops the file hint" do
    session = sessions(:archived)

    output = @tool.call("id" => session.id, "include_transcript" => true)

    assert_includes output, "### Transcript"
    assert_includes output, "I've completed the task for you."
    refute_includes output, "### Transcript File"
  end

  test "transcript_format renders the formatted transcript" do
    session = sessions(:archived)

    output = @tool.call("id" => session.id, "include_transcript" => true, "transcript_format" => "text")

    assert_includes output, "--- User ---"
    assert_includes output, "--- Assistant ---"
    assert_includes output, "I've completed the task for you."
  end

  # A freshly spawned session has no transcript yet, and the call a router makes
  # on it is for the status. The section says there is nothing, rather than the
  # whole call failing.
  test "a session with no transcript still returns its details and an empty transcript section" do
    %w[raw text conversation].each do |mode|
      args = { "id" => sessions(:running).id, "include_transcript" => true }
      args["transcript_format"] = "json" if mode == "text"
      args["transcript_conversation_only"] = true if mode == "conversation"

      output = @tool.call(args)

      assert_includes output, "- **Status:** running", mode
      assert_includes output, "- **Events:** 0 in total.", mode
      assert_includes output, "- **Returned:** nothing — the requested range is empty (the transcript has no events).", mode
    end
  end

  # --- bounded transcript slices -------------------------------------------

  # Three events per turn: a question, an answer carrying a Bash tool call, and
  # the tool's output. ~1,300 characters a turn of raw JSONL.
  def slice_transcript(turns, answer_pad: 0)
    (0...turns).flat_map do |t|
      [
        { "type" => "user", "message" => { "role" => "user", "content" => "question #{t}" } },
        { "type" => "assistant", "message" => { "role" => "assistant", "content" => [
          { "type" => "text", "text" => "answer #{t}#{' padding' * answer_pad}" },
          { "type" => "tool_use", "id" => "tu_#{t}", "name" => "Bash", "input" => { "command" => "ls #{'/deep' * 60}" } }
        ] } },
        { "type" => "user", "message" => { "role" => "user", "content" => [
          { "type" => "tool_result", "tool_use_id" => "tu_#{t}", "content" => "TOOL-OUTPUT-#{t} #{'x' * 900}" }
        ] } }
      ]
    end.map { |event| JSON.generate(event) }.join("\n") + "\n"
  end

  def session_with_transcript(content)
    sessions(:archived).tap { |session| session.update!(transcript: content) }
  end

  # The slice sits between the queue and the Git Configuration section.
  def transcript_section(output)
    output[output.index("### Transcript\n")...output.index("\n### Git Configuration")].chomp
  end

  test "renders a requested slice ahead of the bulky sections, so a result cut to a fixed length keeps it" do
    session = session_with_transcript(slice_transcript(3))
    session.update!(goal: "Ship the fix. " * 400, prompt: "p" * 6_000)

    output = @tool.call("id" => session.id, "transcript_last_messages" => 1)

    transcript_at = output.index("### Transcript\n")
    assert transcript_at < output.index("### Git Configuration")
    assert transcript_at < output.index("### Execution")
    assert transcript_at < output.index("### Session Hierarchy")
    assert transcript_at < output.index("### Human Messages")
    assert transcript_at > output.index("### Queued Messages")
    # Live Mode shows its model the head of a result; the answer must be in it.
    head = output.first(LiveConversationTurn::MODEL_OUTPUT_LIMIT)
    assert_includes head, transcript_section(output).strip
  end

  test "cuts a long goal to the prompt budget and says how to get the rest" do
    session = sessions(:needs_input)
    goal = "#{'Ship the fix. ' * 150}TAIL" # 2,104 characters
    session.update!(goal: goal)

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Goal:** #{goal.first(Mcp::Tools::GetSession::MAX_PROMPT_CHARS)}..."
    refute_includes output, "TAIL"
    assert_includes output, "... _Truncated: 1,000 of 2,104 characters shown. Pass `verbose: true` for the whole goal._"
    assert_includes @tool.call("id" => session.id, "verbose" => true), "- **Goal:** #{goal}\n"
  end

  test "include_transcript alone returns the newest events under the default cap, and says how to page" do
    content = slice_transcript(100) # 300 events, ~130k characters
    session = session_with_transcript(content)

    output = @tool.call("id" => session.id, "include_transcript" => true)
    section = transcript_section(output)

    assert_operator section.length, :<, Mcp::TranscriptSlice::DEFAULT_MAX_CHARS + 2_000
    assert_includes section, "- **Events:** 300 in total."
    assert_includes section, "no selector given, so the newest events that fit the cap"
    assert_includes section, "- **Character cap:** 40,000 (≈10,000 tokens) — the default"
    assert_includes section, content.lines.last.chomp
    refute_includes section, content.lines.first.chomp

    first_returned = section[/- \*\*Returned:\*\* events #(\d+)–#299/, 1].to_i
    assert_operator first_returned, :>, 0
    assert_includes section, "- **Truncated:** yes — the 40,000-character cap was reached; events #0–##{first_returned - 1}"
    assert_includes section, "`transcript_from: 0, transcript_to: #{first_returned}`"
    assert_includes section, "[… events #0–##{first_returned - 1} not shown (character cap reached)."
    refute_includes output, "### Transcript File"
  end

  test "transcript_tail returns the last N events and points at the earlier ones" do
    content = slice_transcript(10)
    session = session_with_transcript(content)

    section = transcript_section(@tool.call("id" => session.id, "transcript_tail" => 3))

    assert_includes section, "- **Returned:** events #27–#29 as raw JSONL"
    assert_includes section, "- **Not truncated:** every event in the requested range is returned."
    assert_includes section, "earlier: events #0–#26 (`transcript_from: 0, transcript_to: 27`)"
    assert_includes section, content.lines[27..].join
    refute_includes section, content.lines[26].chomp
  end

  test "transcript_head returns the first N events and points at the later ones" do
    content = slice_transcript(10)
    session = session_with_transcript(content)

    section = transcript_section(@tool.call("id" => session.id, "transcript_head" => 2))

    assert_includes section, "- **Returned:** events #0–#1"
    assert_includes section, "later: events #2–#29 (`transcript_from: 2, transcript_to: 30`)"
    assert_includes section, content.lines[0..1].join
    refute_includes section, content.lines[2].chomp
  end

  test "a transcript_from / transcript_to range returns exactly that window" do
    content = slice_transcript(10)
    session = session_with_transcript(content)

    section = transcript_section(@tool.call("id" => session.id, "transcript_from" => 10, "transcript_to" => 13))

    assert_includes section, "- **Requested:** events #10–#12 (transcript_from: 10, transcript_to: 13)."
    assert_equal content.lines[10...13].join, section[/```\n(.*)```/m, 1]
  end

  test "paging forward with the Truncated line's parameters walks the whole range without gaps" do
    content = slice_transcript(20)
    session = session_with_transcript(content)
    seen = []
    from = 0

    12.times do
      section = transcript_section(@tool.call("id" => session.id, "transcript_from" => from, "transcript_max_chars" => 5_000))
      seen.concat(section[/```\n(.*)```/m, 1].lines.reject { |l| l.start_with?("[… events") })
      from = section[/- \*\*Truncated:\*\*.*`transcript_from: (\d+), transcript_to: 60`/, 1]&.to_i
      break if from.nil?
    end

    assert_nil from, "expected the range to be exhausted within twelve pages"
    assert_equal content.lines, seen
  end

  test "transcript_max_chars cuts a head at an event boundary and marks the cut" do
    session = session_with_transcript(slice_transcript(10))

    section = transcript_section(@tool.call("id" => session.id, "transcript_head" => 30, "transcript_max_chars" => 2_000))
    returned_to = section[/- \*\*Returned:\*\* events #0–#(\d+)/, 1].to_i

    assert_operator returned_to, :<, 29
    assert_includes section, "- **Character cap:** 2,000 (≈500 tokens)."
    assert_includes section, "events ##{returned_to + 1}–#29 of the requested range were not returned"
    assert_match(/\[… events ##{returned_to + 1}–#29 not shown \(character cap reached\)\. Fetch them with `transcript_from: #{returned_to + 1}, transcript_to: 30` …\]\n```\z/, section)
  end

  test "an event larger than the whole cap is cut mid-event rather than skipped" do
    session = session_with_transcript(slice_transcript(1, answer_pad: 2_000))

    section = transcript_section(@tool.call("id" => session.id, "transcript_from" => 1, "transcript_to" => 2, "transcript_max_chars" => 1_000))

    assert_includes section, "- **Cut mid-event:** event #1 alone is larger than the cap"
    assert_match(/\[… event #1 cut: showing 800 of [\d,]+ characters\./, section)
    assert_operator section.length, :<, 3_000
  end

  test "transcript_conversation_only keeps human and assistant text and collapses tool traffic" do
    session = session_with_transcript(slice_transcript(3))

    section = transcript_section(@tool.call("id" => session.id, "transcript_conversation_only" => true))

    assert_includes section, "[#0] User: question 0"
    assert_includes section, "[#1] Assistant: answer 0"
    assert_match(%r{\[#1\] \[tool call: Bash\] \{"command":"ls /deep/deep.*\.\.\.$}, section)
    assert_includes section, "[#7] Assistant: answer 2"
    refute_includes section, "TOOL-OUTPUT"
    assert_includes section, "(3 of them have nothing to show in this format and are omitted)"
    section.lines.grep(/^\[#\d+\] \[tool call/).each { |line| assert_operator line.length, :<, 160, line }
  end

  test "transcript_format text prefixes each event with its index" do
    session = session_with_transcript(slice_transcript(2))

    section = transcript_section(@tool.call("id" => session.id, "transcript_format" => "text", "transcript_tail" => 3))

    assert_includes section, "[#3] --- User ---\nquestion 1"
    assert_includes section, "[#4] --- Assistant ---"
    assert_includes section, "plain text, each event prefixed with its [#index]"
  end

  test "transcript_max_chars outside the allowed range is clamped and says so" do
    session = session_with_transcript(slice_transcript(2))

    section = transcript_section(@tool.call("id" => session.id, "transcript_max_chars" => 10))

    assert_includes section, "- **Character cap:** 1,000 (≈250 tokens) — clamped from the requested 10."
  end

  test "conflicting or inverted slice parameters are refused" do
    session = session_with_transcript(slice_transcript(2))

    error = assert_raises(Mcp::ToolError) { @tool.call("id" => session.id, "transcript_head" => 1, "transcript_tail" => 1) }
    assert_match(/at most one of transcript_head, transcript_tail, transcript_last_messages/, error.message)

    error = assert_raises(Mcp::ToolError) { @tool.call("id" => session.id, "transcript_from" => 5, "transcript_to" => 5) }
    assert_match(/transcript_to \(5\) must be greater than transcript_from \(5\)/, error.message)

    error = assert_raises(Mcp::ToolError) { @tool.call("id" => session.id, "transcript_tail" => 0) }
    assert_match(/transcript_tail must be at least 1/, error.message)
  end

  test "a range past the end of the transcript returns nothing and says so" do
    session = session_with_transcript(slice_transcript(1))

    section = transcript_section(@tool.call("id" => session.id, "transcript_from" => 50))

    assert_includes section, "- **Events:** 3 in total."
    assert_includes section, "- **Returned:** nothing — the requested range is empty."
    refute_includes section, "```"
  end

  test "a tail whose newest event is over the cap cuts that event and points at the rest" do
    # #0 the question, #1 an answer far larger than the cap
    session = session_with_transcript(slice_transcript(1, answer_pad: 2_000).lines.first(2).join)

    section = transcript_section(@tool.call("id" => session.id, "transcript_tail" => 2, "transcript_max_chars" => 1_000))

    assert_includes section, "- **Returned:** event #1 as raw JSONL"
    assert_includes section, "- **Cut mid-event:** event #1 alone is larger than the cap"
    assert_includes section, "event #0 of the requested range was not returned. Fetch them with `transcript_from: 0, transcript_to: 1`"
    assert_match(/```\n\[… event #0 not shown \(character cap reached\)\..*\n\{"type":"assistant".*\[… event #1 cut: showing 800 of/m, section)
  end

  test "transcript_to alone reads from the start up to it" do
    content = slice_transcript(2)
    session = session_with_transcript(content)

    section = transcript_section(@tool.call("id" => session.id, "transcript_to" => 2))

    assert_includes section, "- **Requested:** events #0–#1 (transcript_to: 2)."
    assert_equal content.lines[0...2].join, section[/```\n(.*)```/m, 1]
  end

  test "a fractional count is refused rather than rounded" do
    session = session_with_transcript(slice_transcript(1))

    error = assert_raises(Mcp::ToolError) { @tool.call("id" => session.id, "transcript_head" => 1.5) }
    assert_match(/transcript_head must be an integer, got 1.5/, error.message)
    assert_includes transcript_section(@tool.call("id" => session.id, "transcript_head" => 2.0)), "- **Returned:** events #0–#1"
  end

  test "transcript_conversation_only false does not turn the transcript on" do
    output = @tool.call("id" => sessions(:archived).id, "transcript_conversation_only" => "false")

    refute_includes output, "### Transcript\n"
    assert_includes output, "### Transcript File"
  end

  test "transcript_format alone implies include_transcript" do
    output = @tool.call("id" => sessions(:archived).id, "transcript_format" => "text")

    assert_includes output, "[#1] --- Assistant ---"
  end

  test "conversation only reads a Codex rollout through its normalizer" do
    session = sessions(:archived)
    session.update!(agent_runtime: "codex", transcript: [
      { "type" => "session_meta", "timestamp" => "2025-11-12T12:00:00Z", "payload" => { "id" => "codex-1" } },
      { "type" => "response_item", "timestamp" => "2025-11-12T12:00:01Z",
        "payload" => { "type" => "message", "role" => "user", "content" => [ { "type" => "input_text", "text" => "fix the build" } ] } },
      { "type" => "response_item", "timestamp" => "2025-11-12T12:00:02Z",
        "payload" => { "type" => "function_call", "call_id" => "c1", "name" => "shell", "arguments" => JSON.generate({ "command" => [ "make" ] }) } },
      { "type" => "response_item", "timestamp" => "2025-11-12T12:00:03Z",
        "payload" => { "type" => "function_call_output", "call_id" => "c1", "output" => "CODEX-TOOL-OUTPUT" } },
      { "type" => "response_item", "timestamp" => "2025-11-12T12:00:04Z",
        "payload" => { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "build fixed" } ] } }
    ].map { |event| JSON.generate(event) }.join("\n") + "\n")

    section = transcript_section(@tool.call("id" => session.id, "transcript_conversation_only" => true))

    assert_includes section, "[#1] User: fix the build"
    assert_includes section, "[#2] [tool call: shell] {\"command\":[\"make\"]}"
    assert_includes section, "[#4] Assistant: build fixed"
    refute_includes section, "CODEX-TOOL-OUTPUT"
  end

  test "the file hint tells a caller without disk access how to read a slice" do
    output = @tool.call("id" => sessions(:archived).id)

    assert_includes output, "transcript_last_messages: 10"
    assert_includes output, "transcript_conversation_only: true, transcript_tail: 20"
  end

  # --- transcript_last_messages: the last N messages, not N events -----------

  # A question, a burst of `tools` tool-only assistant turns (each a call and its
  # output — two events), then a final answer. The shape that makes an event
  # tail come back nearly empty.
  def burst_transcript(tools)
    events = [ { "type" => "user", "message" => { "role" => "user", "content" => "please fix the build" } } ]
    tools.times do |i|
      events << { "type" => "assistant", "message" => { "role" => "assistant", "content" => [
        { "type" => "tool_use", "id" => "tu_#{i}", "name" => i.even? ? "Bash" : "Edit", "input" => { "n" => i } }
      ] } }
      events << { "type" => "user", "message" => { "role" => "user", "content" => [
        { "type" => "tool_result", "tool_use_id" => "tu_#{i}", "content" => "BURST-OUTPUT-#{i}" }
      ] } }
    end
    events << { "type" => "assistant", "message" => { "role" => "assistant", "content" => [ { "type" => "text", "text" => "the build is fixed" } ] } }
    events.map { |event| JSON.generate(event) }.join("\n") + "\n"
  end

  test "transcript_last_messages counts messages, so a burst of tool calls cannot crowd them out" do
    session = session_with_transcript(burst_transcript(40)) # 82 events

    by_events = transcript_section(@tool.call("id" => session.id, "transcript_conversation_only" => true, "transcript_tail" => 20))
    refute_includes by_events, "please fix the build", "the premise: an event tail misses the question"

    section = transcript_section(@tool.call("id" => session.id, "transcript_last_messages" => 2))

    assert_includes section, "- **Requested:** the last 2 messages (transcript_last_messages: 2)."
    assert_includes section, "- **Returned:** 2 messages from events #0–#81"
    assert_equal [
      "[#0] User: please fix the build",
      "[… 40 tool calls (Bash ×20, Edit ×20) in events #1–#80 …]",
      "[#81] Assistant: the build is fixed"
    ], section[/```\n(.*)```/m, 1].lines.map(&:chomp)
    refute_includes section, "BURST-OUTPUT"
    refute_includes section, "Outside the returned window"
  end

  test "transcript_last_messages stops at N and points at everything earlier" do
    session = session_with_transcript(slice_transcript(3)) # 9 events

    section = transcript_section(@tool.call("id" => session.id, "transcript_last_messages" => 2))

    assert_equal [
      "[#6] User: question 2",
      "[#7] Assistant: answer 2",
      "[… 1 tool call (Bash) in events #7–#8 …]"
    ], section[/```\n(.*)```/m, 1].lines.map(&:chomp)
    assert_includes section, "- **Outside the returned window:** earlier: events #0–#5 (`transcript_from: 0, transcript_to: 6`)."
    refute_includes section, "Truncated"
  end

  test "transcript_last_messages says so when the transcript holds fewer messages than asked for" do
    session = session_with_transcript(slice_transcript(1))

    section = transcript_section(@tool.call("id" => session.id, "transcript_last_messages" => 50))

    assert_includes section, "- **Returned:** 2 messages from events #0–#2"
    assert_includes section, "- **Not truncated:** the whole transcript holds only 2 messages, and all of them are returned."
  end

  test "transcript_last_messages stops at the character cap and says how to read the rest" do
    session = session_with_transcript(slice_transcript(10, answer_pad: 100)) # ~800 characters an answer

    section = transcript_section(@tool.call("id" => session.id, "transcript_last_messages" => 20, "transcript_max_chars" => 2_000))
    found = section[/- \*\*Returned:\*\* (\d+) messages/, 1].to_i

    assert_operator found, :<, 20
    assert_operator found, :>, 0
    assert_includes section, "- **Truncated:** yes — the 2,000-character cap was reached after #{found} of 20 messages."
    assert_operator section[/```\n(.*)```/m, 1].length, :<=, 2_000
  end

  test "transcript_last_messages cuts a single message larger than the cap rather than returning nothing" do
    session = session_with_transcript(slice_transcript(1, answer_pad: 2_000))

    section = transcript_section(@tool.call("id" => session.id, "transcript_last_messages" => 3, "transcript_max_chars" => 1_000))

    assert_includes section, "- **Cut mid-event:** event #1 alone is larger than the cap"
    assert_match(/\[#1\] Assistant: answer 0.*\[… event #1 cut: showing \d+ of/m, section)
  end

  test "transcript_last_messages reads a Codex rollout through its normalizer" do
    session = sessions(:archived)
    session.update!(agent_runtime: "codex", transcript: [
      { "type" => "session_meta", "timestamp" => "2025-11-12T12:00:00Z", "payload" => { "id" => "codex-1" } },
      { "type" => "response_item", "timestamp" => "2025-11-12T12:00:01Z",
        "payload" => { "type" => "message", "role" => "user", "content" => [ { "type" => "input_text", "text" => "fix the build" } ] } },
      { "type" => "response_item", "timestamp" => "2025-11-12T12:00:02Z",
        "payload" => { "type" => "function_call", "call_id" => "c1", "name" => "shell", "arguments" => JSON.generate({ "command" => [ "make" ] }) } },
      { "type" => "response_item", "timestamp" => "2025-11-12T12:00:03Z",
        "payload" => { "type" => "function_call_output", "call_id" => "c1", "output" => "CODEX-TOOL-OUTPUT" } },
      { "type" => "response_item", "timestamp" => "2025-11-12T12:00:04Z",
        "payload" => { "type" => "message", "role" => "assistant", "content" => [ { "type" => "output_text", "text" => "build fixed" } ] } }
    ].map { |event| JSON.generate(event) }.join("\n") + "\n")

    section = transcript_section(@tool.call("id" => session.id, "transcript_last_messages" => 5))

    assert_equal [ "[#1] User: fix the build", "[… 1 tool call (shell) in events #2–#3 …]", "[#4] Assistant: build fixed" ],
      section[/```\n(.*)```/m, 1].lines.map(&:chomp)
    refute_includes section, "CODEX-TOOL-OUTPUT"
  end

  test "transcript_last_messages shows a compaction, and neither it nor the summary after it counts as a message" do
    session = session_with_transcript([
      { "type" => "user", "message" => { "role" => "user", "content" => "before the compaction" } },
      { "type" => "system", "subtype" => "compact_boundary", "content" => "Conversation compacted" },
      { "type" => "user", "isCompactSummary" => true, "message" => { "role" => "user", "content" => "This session is being continued. SUMMARY-TEXT" } },
      { "type" => "assistant", "message" => { "role" => "assistant", "content" => [ { "type" => "text", "text" => "carrying on" } ] } }
    ].map { |event| JSON.generate(event) }.join("\n") + "\n")

    section = transcript_section(@tool.call("id" => session.id, "transcript_last_messages" => 2))

    assert_includes section, "[#0] User: before the compaction"
    assert_includes section, "[#2] [context compacted — the summary it left is omitted]"
    assert_includes section, "[#3] Assistant: carrying on"
    refute_includes section, "SUMMARY-TEXT"
    assert_includes section, "- **Returned:** 2 messages from events #0–#3"
  end

  test "transcript_last_messages counts an Agent spawn as one tool call" do
    session = session_with_transcript([
      { "type" => "user", "message" => { "role" => "user", "content" => "go" } },
      { "type" => "assistant", "message" => { "role" => "assistant", "content" => [
        { "type" => "tool_use", "id" => "a1", "name" => "Agent", "input" => { "description" => "review", "prompt" => "x" } }
      ] } },
      { "type" => "assistant", "message" => { "role" => "assistant", "content" => [ { "type" => "text", "text" => "reviewed" } ] } }
    ].map { |event| JSON.generate(event) }.join("\n") + "\n")

    section = transcript_section(@tool.call("id" => session.id, "transcript_last_messages" => 5))

    assert_includes section, "[… 1 tool call (Agent) in event #1 …]"
  end

  test "transcript_last_messages on a transcript of only tool traffic folds it and says there are no messages" do
    session = session_with_transcript(burst_transcript(3).lines[1..-2].join) # the six tool events, no messages

    section = transcript_section(@tool.call("id" => session.id, "transcript_last_messages" => 5))

    assert_includes section, "- **Returned:** 0 messages from events #0–#5"
    assert_includes section, "[… 3 tool calls (Bash ×2, Edit) in events #0–#5 …]"
    assert_includes section, "- **Not truncated:** the whole transcript holds only 0 messages"
  end

  test "transcript_last_messages on an empty transcript says it has nothing" do
    section = transcript_section(@tool.call("id" => sessions(:running).id, "transcript_last_messages" => 5))

    assert_includes section, "- **Returned:** nothing — the transcript has no events."
  end

  test "transcript_last_messages is refused alongside another selector, or out of range" do
    session = session_with_transcript(slice_transcript(1))

    error = assert_raises(Mcp::ToolError) { @tool.call("id" => session.id, "transcript_last_messages" => 2, "transcript_tail" => 2) }
    assert_match(/at most one of/, error.message)

    error = assert_raises(Mcp::ToolError) { @tool.call("id" => session.id, "transcript_last_messages" => 0) }
    assert_match(/transcript_last_messages must be at least 1/, error.message)

    error = assert_raises(Mcp::ToolError) { @tool.call("id" => session.id, "transcript_last_messages" => 201) }
    assert_match(/transcript_last_messages must be at most 200/, error.message)
  end

  # Every session reaches get_session through the auto-injected self_session
  # surface, and the scoped read-only tier; the selector has to be on both.
  test "transcript_last_messages is offered on the self-session and read-only surfaces" do
    [ "self_session", "sessions_readonly" ].each do |group|
      klass = Mcp::Registry.tools_for([ group ]).find { |tool| tool.tool_name == "get_session" }
      assert klass, group
      assert_includes klass.input_schema.to_h[:properties].keys.map(&:to_s), "transcript_last_messages", group
    end
  end

  test "include_logs paginates the session logs" do
    session = sessions(:running)

    output = @tool.call("id" => session.id, "include_logs" => true)

    assert_includes output, "### Logs (#{session.logs.count} total, page 1 of 1)"
    assert_includes output, "**[INFO]**"
    assert_includes output, "Agent started successfully"

    paged = @tool.call("id" => session.id, "include_logs" => true, "logs_per_page" => 1)
    assert_includes paged, "*More logs available. Use logs_page=2 to see the next page.*"
  end

  test "include_subagent_transcripts reports an empty list" do
    output = @tool.call("id" => sessions(:running).id, "include_subagent_transcripts" => true)

    assert_includes output, "### Subagent Transcripts (0 total, page 1 of 0)"
    assert_includes output, "No subagent transcripts found."
  end

  test "session can be addressed by slug" do
    session = sessions(:running)
    session.update!(slug: "mcp-get-session-slug")

    output = @tool.call("id" => "mcp-get-session-slug")

    assert_includes output, "- **ID:** #{session.id}"
    assert_includes output, "- **Slug:** mcp-get-session-slug"
  end

  test "missing session raises a tool error" do
    assert_raises(Mcp::ToolError) { @tool.call("id" => 999_999) }
    assert_raises(Mcp::ToolError) { @tool.call({}) }
  end

  # An agent reading its own session has to be able to tell a deferred turn from a
  # stuck one — and, when the gate refused a WAKE rather than a first start, that
  # the prompt it was woken for is still coming.
  test "a session the starvation lane admitted says so" do
    session = Session.create!(
      prompt: "work", git_root: "https://github.com/test/repo.git", status: :running,
      scheduling_class: SessionGenesis::SPOT,
      metadata: {
        SpotSessionHold::STARVATION_ADMITTED_AT => 10.minutes.ago.utc.iso8601,
        SpotSessionHold::STARVATION_ADMITTED_AFTER_HOLDS => 127,
        SpotSessionHold::STARVATION_ADMITTED_AFTER_SECONDS => 5.days.to_i
      }
    )

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Admitted by the starvation lane:** This turn was admitted by the starvation lane"
    assert_includes output, "held it 127 times over 5 days"
    assert_includes output, "It runs to its end"
  end

  test "a spot session held before its next turn says so, and says the prompt survives" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::SPOT, metadata: {
      SpotSessionHold::HELD_REASON => "at_utilization_limit",
      SpotSessionHold::HELD_DETAIL => "Holding spot sessions: 5-hour window at 87% of its 65% target.",
      SpotSessionHold::HELD_AT => 20.minutes.ago.utc.iso8601,
      SpotSessionHold::HELD_RETRY_AT => 40.minutes.from_now.utc.iso8601,
      SpotSessionHold::HELD_COUNT => 3,
      SpotSessionHold::HELD_TURN => SpotSessionHold::TURN_RESUME
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "**Spot gate: next turn held (`at_utilization_limit`):**"
    assert_includes output, "- **Hold re-check:** Next check"
    # The count rides with the age of the ladder — the two numbers that tell a
    # session held three times from one held 127 times (tadasant/zimmer#693).
    assert_includes output, "- **Waiting:** Waiting on this ladder for 20 minutes"
    assert_includes output, "3 holds so far"
    assert_includes output, "The starvation lane admits it once it has waited 24 hours"
    assert_includes output, "The prompt that woke it is not lost"
  end

  # The detail above is a SNAPSHOT of what the gate said at `spot_hold_at`, and an
  # agent reading its own session had no way to tell. Session 7507 read back "5 of
  # 5 session slots taken" eleven hours after the gate had returned to
  # `within_limits` at 1 of 5 — the same fossil the session page showed, in the
  # same words, which is why both surfaces now render it from one object.
  test "a held session says how old the gate reading is, and names an overdue re-check" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::SPOT, metadata: {
      SpotSessionHold::HELD_AT => 11.hours.ago.utc.iso8601,
      SpotSessionHold::HELD_REASON => "fleet_at_cap",
      SpotSessionHold::HELD_DETAIL => "Holding spot sessions: 5 of 5 session slots taken.",
      SpotSessionHold::HELD_RETRY_AT => 10.hours.ago.utc.iso8601,
      SpotSessionHold::HELD_COUNT => 145,
      SpotSessionHold::HELD_TURN => SpotSessionHold::TURN_RESUME
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "- **As of:** That was the gate's reading about 11 hours ago"
    assert_includes output, "not a live one"
    assert_includes output, "Its re-check was due about 10 hours ago"
    assert_includes output, "has not fired, so the ladder has stalled"
    refute_includes output, "Hold re-check:** Next check"
  end

  # These lines promise the spot-hold sweep will re-arm an overdue re-check, and
  # that sweep only touches sessions dormant in `waiting`. An archived session
  # keeps its hold record deliberately, so reading one back with that promise
  # attached would tell an agent something false about its own session.
  test "a session that is no longer waiting reads back no hold at all" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::SPOT, metadata: {
      SpotSessionHold::HELD_AT => 11.hours.ago.utc.iso8601,
      SpotSessionHold::HELD_REASON => "fleet_at_cap",
      SpotSessionHold::HELD_DETAIL => "Holding spot sessions: 5 of 5 session slots taken.",
      SpotSessionHold::HELD_RETRY_AT => 10.hours.ago.utc.iso8601,
      SpotSessionHold::HELD_COUNT => 145,
      SpotSessionHold::HELD_TURN => SpotSessionHold::TURN_RESUME
    })
    assert_includes @tool.call("id" => session.id), "**Spot gate:"

    session.update_columns(status: Session.statuses[:archived])

    output = @tool.call("id" => session.id)

    refute_includes output, "**Spot gate:"
    refute_includes output, "spot-hold sweep re-arms it automatically"
  end

  # The record and the class contradicting each other in one dump. Session 6934
  # read back `Scheduling class: priority (set on this session)` beside `Held by
  # the spot gate (at_utilization_limit)`, `Holds so far: 52`, under a frozen
  # gate sentence ending "Priority sessions are unaffected" (#423). An agent
  # parsing that has no way to tell which half is true.
  test "a hold record its own class has overtaken says so, and stops advertising the remedy" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::PRIORITY, metadata: {
      SpotSessionHold::HELD_AT => 20.minutes.ago.utc.iso8601,
      SpotSessionHold::HELD_REASON => "at_utilization_limit",
      SpotSessionHold::HELD_DETAIL => "Holding spot sessions: the weekly window is at its target. " \
                                      "Priority sessions are unaffected.",
      SpotSessionHold::HELD_RETRY_AT => 40.minutes.from_now.utc.iso8601,
      SpotSessionHold::HELD_COUNT => 52,
      SpotSessionHold::HELD_TURN => SpotSessionHold::TURN_RESUME
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Superseded by this session's class:**"
    assert_includes output, SpotSessionHold::PROMOTED_SENTENCE
    assert_includes output, "The prompt that woke it is not lost"
    refute_includes output, "Promote this session to priority to run it now",
      "the advertised remedy must not be offered to a session that has already used it"
  end

  test "a spot session still carrying its own hold is not reported as superseded" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::SPOT, metadata: {
      SpotSessionHold::HELD_AT => 20.minutes.ago.utc.iso8601,
      SpotSessionHold::HELD_REASON => "at_utilization_limit",
      SpotSessionHold::HELD_DETAIL => "Holding spot sessions: the weekly window is at its target.",
      SpotSessionHold::HELD_RETRY_AT => 40.minutes.from_now.utc.iso8601,
      SpotSessionHold::HELD_COUNT => 3,
      SpotSessionHold::HELD_TURN => SpotSessionHold::TURN_RESUME
    })

    output = @tool.call("id" => session.id)

    refute_includes output, "Superseded by this session's class"
    assert_includes output, "Promote this session to priority to run it now"
  end

  test "a spot session held at the starting line does not claim a queued prompt" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::SPOT, metadata: {
      SpotSessionHold::HELD_REASON => "fleet_at_cap",
      SpotSessionHold::HELD_DETAIL => "Holding spot sessions: 10 of 10 session slots taken.",
      SpotSessionHold::HELD_COUNT => 1,
      SpotSessionHold::HELD_TURN => SpotSessionHold::TURN_START
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "**Spot gate: start held (`fleet_at_cap`):**"
    refute_includes output, "The prompt that woke it is not lost"
  end

  # The pause branch is reached through the ranking now rather than rendered
  # unconditionally, so it needs positive coverage and not only the refutations
  # the multi-mechanism tests below make.
  test "a spot session paused mid-run by the ceiling reads back the pause" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::SPOT, metadata: {
      SpotSessionPause::PAUSED_AT => "2026-08-22T16:59:15Z",
      SpotSessionPause::PAUSED_REASON => "at_utilization_limit",
      SpotSessionPause::PAUSED_DETAIL => "Pausing spot sessions: the 5-hour window's spot budget is spent.",
      SpotSessionPause::PAUSED_COUNT => 2
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Paused mid-run by the spot ceiling:** Pausing spot sessions:"
    assert_includes output, "- **Paused at:** 2026-08-22T16:59:15Z"
    assert_includes output, "- **Pauses so far:** 2"
    assert_includes output, "- **Resumes when:** the pool's utilization falls"
  end

  # The other shape that shares the pause record. Nothing interrupted this session,
  # so it must not be described as a casualty of the ceiling.
  test "a session parked in the spot queue deliberately reads back as deliberate" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::SPOT, metadata: {
      SpotSessionPause::PAUSED_AT => "2026-08-22T16:59:15Z",
      SpotSessionPause::PAUSED_REASON => SpotSessionPause::QUEUED_REASON,
      SpotSessionPause::PAUSED_DETAIL => "Parked in the spot queue on request.",
      SpotSessionPause::PAUSED_COUNT => 1
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Parked in the spot queue deliberately:**"
    refute_includes output, "- **Paused mid-run by the spot ceiling:**"
  end

  # A record with no parseable stamp still gets named, without an empty " from ."
  # where its timestamp would go.
  test "a superseded mechanism with no usable timestamp is named without one" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::SPOT, metadata: {
      SpotSessionPause::PAUSED_AT => "not a timestamp",
      SpotSessionPause::PAUSED_REASON => "at_utilization_limit",
      SpotSessionPause::PAUSED_DETAIL => "Pausing spot sessions: the 5-hour window's spot budget is spent.",
      SpotSessionPause::PAUSED_COUNT => 2,
      "auth_outage_reason" => AuthOutageParkService::QUOTA_EXHAUSTED,
      "auth_outage_parked_at" => "2026-08-22T16:59:30Z"
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "**Also on the record, and not why it is waiting now:** a spot ceiling " \
                            "pause. It is older than the reason above."
  end

  # tadasant/zimmer#608. A session that left `running` for `waiting` with no park,
  # no pause and no armed wake used to render NOTHING here — which is exactly what
  # made the reported bounce invisible to the caller that had just woken it.
  test "a dormant session no mechanism claims still says why it stopped" do
    session = sessions(:running)
    session.update!(status: :waiting, metadata: {
      Sessions::StopRecord::REASON => Sessions::StopRecord::UNATTRIBUTED,
      Sessions::StopRecord::DETAIL => "Went dormant with nothing on the record naming a cause.",
      Sessions::StopRecord::AT => "2026-08-22T17:16:20Z"
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "**Went dormant with no attributable cause at 2026-08-22T17:16:20Z.**"
    assert_includes output, "Treat a wake of this session as unconfirmed until it is re-read"
  end

  test "an ordinary dormancy names its recorded reason in one line" do
    session = sessions(:running)
    session.update!(status: :waiting, metadata: {
      Sessions::StopRecord::REASON => Sessions::StopRecord::SCHEDULED_WAKE,
      Sessions::StopRecord::DETAIL => "Slept on a wake-up it has armed.",
      Sessions::StopRecord::AT => "2026-08-22T17:16:20Z"
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Dormant because:** `scheduled_wake`"
    assert_includes output, "Slept on a wake-up it has armed."
  end

  # The park mechanisms keep their own richer rendering — the stop record is the
  # fallback for what they do not claim, not a second answer beside them.
  test "a park mechanism still outranks the stop record" do
    session = sessions(:running)
    session.update!(status: :waiting, metadata: {
      "auth_outage_reason" => AuthOutageParkService::QUOTA_EXHAUSTED,
      "auth_outage_parked_at" => "2026-08-22T11:50:51Z",
      Sessions::StopRecord::REASON => Sessions::StopRecord::AUTH_OUTAGE_PARK,
      Sessions::StopRecord::DETAIL => "Parked because the runtime's login pool had nothing usable.",
      Sessions::StopRecord::AT => "2026-08-22T11:50:51Z"
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Parked for an auth outage"
    refute_includes output, "- **Dormant because:**"
  end

  # An auth-outage park has its own resume owner — the quota-recovery path, not
  # the spot gate — and until #642 it was the one dormancy this tool could not say
  # out loud. A session parked on an empty login pool read back nothing at all.
  test "an auth-outage park is rendered, and says what brings the session back" do
    session = sessions(:running)
    session.update!(status: :waiting, metadata: {
      "auth_outage_reason" => AuthOutageParkService::QUOTA_EXHAUSTED,
      "auth_outage_parked_at" => "2026-08-22T11:50:51Z",
      "auth_outage_pool_recovers_at" => 2.hours.from_now.utc.iso8601
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Parked for an auth outage (`quota_exhausted`):** every Claude Code " \
                            "account is over its quota"
    assert_includes output, "- **Parked at:** 2026-08-22T11:50:51Z"
    assert_includes output, "- **Resumes when:** the account pool recovers"
    assert_includes output, "- **Pool's earliest reset:**"
    assert_includes output, "Nothing fires at it."
  end

  # A failed login is a different sentence from an exhausted quota, and the two
  # want different things from a reader.
  test "an unrecoverable auth park names the login failure rather than a quota" do
    session = sessions(:running)
    session.update!(status: :waiting, metadata: {
      "auth_outage_reason" => AuthOutageParkService::AUTH_UNRECOVERABLE,
      "auth_outage_parked_at" => "2026-08-22T11:50:51Z"
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Parked for an auth outage (`auth_unrecoverable`):** the runtime reported"
    assert_includes output, "re-injecting credentials did not fix it."
    refute_includes output, "- **Pool's earliest reset:**"
  end

  # A spot session is woken by the ranked fleet wake in precedence order, not
  # simply "when the pool recovers" — promising it the next wake would overstate
  # what it gets, exactly as the session page's banner is careful not to.
  test "a parked spot session is told the fleet wake reaches it in precedence order" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::SPOT, precedence: 640, metadata: {
      "auth_outage_reason" => AuthOutageParkService::QUOTA_EXHAUSTED,
      "auth_outage_parked_at" => "2026-08-22T11:50:51Z"
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "the ranked fleet wake reaches it in precedence order (currently 640)"
  end

  # tadasant/zimmer#617: this output is what the ranked fleet wake reads to decide
  # what to restart, and half the parked population is not its to touch. The
  # boundary has to be stated here rather than inferred from the scheduling class,
  # which is the arrangement that let both mechanisms claim the priority parks.
  test "a parked priority session says outright that the fleet wake must not restart it" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::PRIORITY, metadata: {
      "auth_outage_reason" => AuthOutageParkService::QUOTA_EXHAUSTED,
      "auth_outage_parked_at" => "2026-08-22T11:50:51Z"
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Woken by:** Zimmer's own auth-outage sweep"
    assert_includes output, "the fleet wake must not restart it"
    assert_includes output, "- **Resumes when:** the account pool recovers"
  end

  test "a parked spot session says the fleet wake is the one that starts it" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::SPOT, metadata: {
      "auth_outage_reason" => AuthOutageParkService::QUOTA_EXHAUSTED,
      "auth_outage_parked_at" => "2026-08-22T11:50:51Z"
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Woken by:** the ranked fleet wake (the `quota_available` event)"
    refute_includes output, "must not restart it"
  end

  # Session 6808, as reported (#642): the headline named a start-hold whose own
  # re-check was two days in the past, while an auth-outage park a full day newer
  # sat beside it unrendered — pointing every reader at the spot gate when the
  # account pool was what this session was waiting on.
  test "an expired start-hold beside a newer outage park reads back the park" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::SPOT, metadata: {
      SpotSessionHold::HELD_AT => "2026-08-21T11:16:53Z",
      SpotSessionHold::HELD_RETRY_AT => "2026-08-21T12:18:21Z",
      SpotSessionHold::HELD_REASON => "at_utilization_limit",
      SpotSessionHold::HELD_DETAIL => "Holding spot sessions: 5-hour window at 87% of its 65% target.",
      SpotSessionHold::HELD_COUNT => 25,
      SpotSessionHold::HELD_TURN => SpotSessionHold::TURN_START,
      "auth_outage_reason" => AuthOutageParkService::QUOTA_EXHAUSTED,
      "auth_outage_parked_at" => "2026-08-22T11:50:51Z"
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Parked for an auth outage (`quota_exhausted`):**"
    refute_includes output, "- **Spot gate: start held"
    # The hold is still named — it is a real record — but as superseded, and with
    # the reason the sweep is not coming for it. The old output promised the
    # opposite in the same breath.
    assert_includes output, "**Also on the record, and not why it is waiting now:** a spot-gate hold " \
                            "(`at_utilization_limit`) from 2026-08-21T11:16:53Z."
    assert_includes output, "nothing is coming to re-arm it"
    refute_includes output, "spot-hold sweep re-arms it automatically"
  end

  # Session 7503, as reported (#642): a ceiling pause fifteen seconds OLDER than
  # the park beside it. Fifteen seconds is still newer, and the two resume from
  # different places.
  test "a ceiling pause fifteen seconds older than the park reads back the park" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::SPOT, metadata: {
      SpotSessionPause::PAUSED_AT => "2026-08-22T16:59:15Z",
      SpotSessionPause::PAUSED_REASON => "at_utilization_limit",
      SpotSessionPause::PAUSED_DETAIL => "Pausing spot sessions: the 5-hour window's spot budget is spent.",
      SpotSessionPause::PAUSED_COUNT => 2,
      "auth_outage_reason" => AuthOutageParkService::QUOTA_EXHAUSTED,
      "auth_outage_parked_at" => "2026-08-22T16:59:30Z"
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Parked for an auth outage (`quota_exhausted`):**"
    refute_includes output, "- **Paused mid-run by the spot ceiling:**"
    assert_includes output, "**Also on the record, and not why it is waiting now:** a spot ceiling pause " \
                            "from 2026-08-22T16:59:15Z. It is older than the reason above."
  end

  # Recency, not a pecking order. A park that has been sitting there since
  # yesterday does not outrank the hold the gate took this afternoon.
  test "a live hold taken after the park takes the headline back from it" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::SPOT, metadata: {
      "auth_outage_reason" => AuthOutageParkService::QUOTA_EXHAUSTED,
      "auth_outage_parked_at" => 1.day.ago.utc.iso8601,
      SpotSessionHold::HELD_AT => 20.minutes.ago.utc.iso8601,
      SpotSessionHold::HELD_RETRY_AT => 40.minutes.from_now.utc.iso8601,
      SpotSessionHold::HELD_REASON => "fleet_at_cap",
      SpotSessionHold::HELD_DETAIL => "Holding spot sessions: 5 of 5 session slots taken.",
      SpotSessionHold::HELD_COUNT => 1,
      SpotSessionHold::HELD_TURN => SpotSessionHold::TURN_START
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Spot gate: start held (`fleet_at_cap`):**"
    assert_includes output, "- **Hold re-check:** Next check"
    refute_includes output, "- **Parked for an auth outage"
    assert_includes output, "**Also on the record, and not why it is waiting now:** an auth-outage park " \
                            "(`quota_exhausted`)"
  end
  # ==========================================================================
  # Payload size: what the default cuts, and how it says so (#652)
  # ==========================================================================

  # The whole point of the default. Everything a fleet-maintenance skill reads to
  # classify a waiting session is short, and none of it is behind `verbose`.
  test "the scheduling fields a classifier reads are never cut" do
    session = sessions(:running)
    session.update!(status: :waiting, scheduling_class: SessionGenesis::SPOT, prompt: "p" * 40_000, metadata: {
      "auth_outage_reason" => AuthOutageParkService::QUOTA_EXHAUSTED,
      "auth_outage_parked_at" => "2026-08-22T16:59:15Z",
      "active_follow_up_prompt" => "f" * 40_000
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Status:** waiting"
    assert_includes output, "- **Scheduling class:** spot"
    assert_includes output, "- **Precedence:** #{session.precedence}"
    assert_includes output, "- **Parked for an auth outage (`quota_exhausted`):**"
    assert_includes output, "- **Parked at:** 2026-08-22T16:59:15Z"
    assert_includes output, '"auth_outage_reason": "quota_exhausted"'
    assert output.length < 8_000, "classification read should be small, was #{output.length}"
  end

  test "a long prompt is cut to the documented budget and says how long it really is" do
    session = sessions(:running)
    session.update!(prompt: "p" * 40_000)
    limit = Mcp::Tools::GetSession::MAX_PROMPT_CHARS

    output = @tool.call("id" => session.id)

    assert_includes output, "#{'p' * limit}..."
    assert_not_includes output, "p" * (limit + 1)
    assert_includes output, "_Truncated: 1,000 of 40,000 characters shown. Pass `verbose: true` for the whole prompt._"
  end

  test "a short prompt is rendered whole with no truncation marker" do
    session = sessions(:running)
    session.update!(prompt: "ship it")

    output = @tool.call("id" => session.id)

    assert_includes output, "### Current Prompt\n```\nship it\n```"
    assert_not_includes output, "Truncated:"
  end

  test "verbose returns the prompt in full" do
    session = sessions(:running)
    session.update!(prompt: "p" * 40_000)

    output = @tool.call("id" => session.id, "verbose" => true)

    assert_includes output, "p" * 40_000
    assert_not_includes output, "Truncated:"
  end

  # Keys and structure are what a caller greps; only the values that are whole
  # prompts get cut, and each says so where it was cut.
  test "long metadata values are cut in place while every key survives" do
    session = sessions(:running)
    session.update!(metadata: {
      "spot_hold_reason" => "fleet_at_cap",
      "active_follow_up_prompt" => "f" * 9_000,
      "nested" => { "deep_prompt" => "d" * 9_000 }
    })
    limit = Mcp::Tools::GetSession::MAX_METADATA_VALUE_CHARS

    output = @tool.call("id" => session.id)

    assert_includes output, '"spot_hold_reason": "fleet_at_cap"'
    assert_includes output, '"active_follow_up_prompt"'
    assert_includes output, '"deep_prompt"'
    assert_includes output, "... [cut: 300 of 9,000 characters shown]"
    assert_includes output, "2 string values longer than #{limit} characters were cut"
    assert_not_includes output, "f" * (limit + 1)
  end

  test "verbose returns the metadata JSON as stored" do
    session = sessions(:running)
    session.update!(metadata: { "active_follow_up_prompt" => "f" * 9_000 })

    output = @tool.call("id" => session.id, "verbose" => true)

    assert_includes output, "f" * 9_000
    assert_not_includes output, "[cut:"
  end

  def provenance_pair
    router = Session.create!(title: "Route it", prompt: "route", agent_runtime: "claude_code",
                             git_root: "https://github.com/test/repo.git")
    worker = Session.create!(title: "Do it", prompt: "do", agent_runtime: "claude_code",
                             git_root: "https://github.com/test/repo.git", parent_session_id: router.id)
    [ router, worker ]
  end

  # The constraint the issue gate wrote down. The record may be summarised; it
  # may not be shortened in a way a reader cannot detect, because a gate reads it
  # to decide whether a human asked for something and is required to hold rather
  # than guess when it cannot tell.
  test "the human-message summary is self-describing rather than silently cut" do
    router, worker = provenance_pair
    HumanMessage.create!(session: worker, author: "tadasant", channel: HumanMessage::WEB_UI,
                         content: "h" * 4_000, occurred_at: 1.hour.ago)
    12.times do |i|
      HumanMessage.create!(session: router, author: "tadasant", channel: HumanMessage::WEB_UI,
                           content: "elsewhere #{i}", occurred_at: (50 - i).minutes.ago)
    end
    limit = Mcp::ProvenanceSections::SUMMARY_CONTENT_LIMIT
    per_origin = Mcp::ProvenanceSections::SUMMARY_ENTRIES_PER_ORIGIN

    output = @tool.call("id" => worker.id)

    # The counts are of the whole record, not of what was rendered.
    assert_includes output, "- **Authored in this session:** 1"
    assert_includes output, "- **Elsewhere in the hierarchy:** 12"
    # It says it is a summary, what it listed, and what it left out.
    assert_includes output, "**This is a summary of the record, not the record.**"
    assert_includes output, "Listed: all 1 authored HERE, and the newest #{per_origin} of 12 " \
                            "authored elsewhere — #{per_origin + 1} of 13 entries."
    assert_includes output, "_#{12 - per_origin} older entries not shown here"
    # And every cut entry carries its own real length and the call that undoes it.
    assert_includes output, "_Truncated: #{limit} of 4,000 characters shown. Full text: " \
                            "`get_session_provenance` on this session, or `get_session` with `verbose: true`._"
    assert_not_includes output, "h" * (limit + 1)
  end

  # The `here` half is what answers "did a human ask THIS session for this?", so
  # a chatty hierarchy must not push it off the list.
  test "every here entry is listed even when the hierarchy is full of elsewhere ones" do
    router, worker = provenance_pair
    30.times do |i|
      HumanMessage.create!(session: router, author: "tadasant", channel: HumanMessage::WEB_UI,
                           content: "elsewhere #{i}", occurred_at: (90 - i).minutes.ago)
    end
    HumanMessage.create!(session: worker, author: "tadasant", channel: HumanMessage::WEB_UI,
                         content: "the ask made here", occurred_at: 90.minutes.ago)

    output = @tool.call("id" => worker.id)

    assert_includes output, "the ask made here"
    assert_includes output, "Listed: all 1 authored HERE"
  end

  # A pointer that cannot deliver is the same failure as a silent cut, reached
  # from the other side. `get_session_provenance` lists the newest 25 — a cap the
  # record has always had — so on a longer record the summary must not send a
  # caller there for entries it will not get.
  test "the summary never points at a call that cannot return what it omitted" do
    router, worker = provenance_pair
    31.times do |i|
      HumanMessage.create!(session: router, author: "tadasant", channel: HumanMessage::WEB_UI,
                           content: "elsewhere #{i}", occurred_at: (120 - i).minutes.ago)
    end
    cap = Mcp::ProvenanceSections::MAX_HUMAN_MESSAGES

    output = @tool.call("id" => worker.id)

    assert_includes output, "`get_session_provenance` on this session returns the newest #{cap} in full, " \
                            "as does `get_session` with `verbose: true` — including every entry listed above."
    assert_includes output, "The 6 older than that window are on the record and counted above, but no " \
                            "MCP call returns them."
    assert_includes output, "26 older entries not shown here — counted above, and 20 of them are returned in " \
                            "full by `get_session_provenance`; the other 6 fall outside its newest-#{cap} " \
                            "window and no MCP call returns them."
    assert_not_includes output, "returns every entry, uncut"
  end

  # The pointer above is only true because the summary's selection is a subset of
  # the uncut rendering's. A `here` entry older than the newest 25 overall is the
  # case that would break it.
  test "an entry the summary lists is always one the uncut rendering lists" do
    router, worker = provenance_pair
    old_here = HumanMessage.create!(session: worker, author: "tadasant", channel: HumanMessage::WEB_UI,
                                    content: "the ask made here, long ago", occurred_at: 200.minutes.ago)
    40.times do |i|
      HumanMessage.create!(session: router, author: "tadasant", channel: HumanMessage::WEB_UI,
                           content: "elsewhere #{i}", occurred_at: (100 - i).minutes.ago)
    end

    summary = @tool.call("id" => worker.id)
    uncut = @tool.call("id" => worker.id, "verbose" => true)

    assert_includes summary, old_here.content
    assert_includes uncut, old_here.content, "the uncut rendering must be a superset of the summary"
  end

  # "Complete" is the strongest word this block has. It must not be read as
  # covering sessions the hierarchy walk never searched.
  test "a truncated hierarchy walk cannot be described as a complete record" do
    session = sessions(:running)
    HumanMessage.create!(session: session, author: "tadasant", channel: HumanMessage::WEB_UI,
                         content: "ship it", occurred_at: 1.hour.ago)
    truncated = SessionHierarchy.new(session)
    truncated.define_singleton_method(:truncated?) { true }
    truncated.define_singleton_method(:truncation_reason) { "walk cut" }
    session.define_singleton_method(:human_message_record) do
      SessionHumanMessages.new(self, hierarchy: truncated)
    end
    @tool.stub(:find_session, session) do
      output = @tool.call("id" => session.id)

      assert_includes output, "**Every entry the hierarchy walk reached is listed below, in full**"
      assert_not_includes output, "- **Complete:**"
    end
  end

  # Boundaries. `TextBudget.over?` is a strict `>`, so a value exactly at its
  # budget is rendered whole and claims no truncation.
  test "a value exactly at its budget is rendered whole and claims nothing" do
    session = sessions(:running)
    session.update!(
      prompt: "p" * Mcp::Tools::GetSession::MAX_PROMPT_CHARS,
      metadata: { "k" => "m" * Mcp::Tools::GetSession::MAX_METADATA_VALUE_CHARS }
    )
    HumanMessage.create!(session: session, author: "tadasant", channel: HumanMessage::WEB_UI,
                         content: "h" * Mcp::ProvenanceSections::SUMMARY_CONTENT_LIMIT, occurred_at: 1.hour.ago)

    output = @tool.call("id" => session.id)

    assert_includes output, "p" * Mcp::Tools::GetSession::MAX_PROMPT_CHARS
    assert_includes output, "m" * Mcp::Tools::GetSession::MAX_METADATA_VALUE_CHARS
    assert_includes output, "h" * Mcp::ProvenanceSections::SUMMARY_CONTENT_LIMIT
    assert_not_includes output, "Truncated:"
    assert_not_includes output, "[cut:"
    assert_includes output, "- **Complete:**"
  end

  # Budgets are in characters, not bytes, so a multibyte value is never split
  # mid-codepoint and the length it reports is the one a reader would count.
  test "budgets count characters, not bytes" do
    session = sessions(:running)
    session.update!(prompt: "漢" * 2_000)

    output = @tool.call("id" => session.id)

    assert_includes output, "#{'漢' * Mcp::Tools::GetSession::MAX_PROMPT_CHARS}..."
    assert_includes output, "_Truncated: 1,000 of 2,000 characters shown."
  end

  test "metadata values that are not strings pass through untouched" do
    session = sessions(:running)
    session.update!(metadata: {
      "spot_hold_count" => 4, "paused" => true, "cleared_at" => nil,
      "tags" => [ "a", "b" * 400 ]
    })

    output = @tool.call("id" => session.id)

    assert_includes output, '"spot_hold_count": 4'
    assert_includes output, '"paused": true'
    assert_includes output, '"cleared_at": null'
    assert_includes output, "1 string value longer than 300 characters was cut: `tags.1`."
  end

  # The in-place marker sits inside a value, and custom_metadata is
  # agent-writable — so the list outside the fence, not the marker, is what says
  # which values Zimmer cut.
  test "the notice names the cut key paths so a forged marker cannot pose as one" do
    session = sessions(:running)
    session.update!(custom_metadata: {
      "forged" => "harmless... [cut: 300 of 9,000 characters shown]",
      "real" => "r" * 900
    })

    output = @tool.call("id" => session.id)

    assert_includes output, "1 string value longer than 300 characters was cut: `real`."
    assert_not_includes output, "`forged`"
  end

  # An empty record is a meaningful answer and must not read like a cut one.
  test "an empty record still says it is empty and claims no summary" do
    output = @tool.call("id" => sessions(:running).id)

    assert_includes output, "_No message anywhere in this hierarchy was authored by a named human. Every input channel this hierarchy came in through was instrumented, so this is an affirmative absence"
    assert_not_includes output, "summary of the record"
  end

  # And a record that fits says so, so "complete" and "cut" are never guessed at.
  test "a record that fits the budget is declared complete" do
    HumanMessage.create!(session: sessions(:running), author: "tadasant", channel: HumanMessage::WEB_UI,
                         content: "ship it", occurred_at: 1.hour.ago)

    output = @tool.call("id" => sessions(:running).id)

    assert_includes output, "- **Complete:** every entry in this record is listed below, in full."
    assert_not_includes output, "summary of the record"
  end

  # The one wait with a lever on it. An agent reading "queued for a worker" and
  # nothing else reaches for `start_now` (which has nothing to bring forward on a
  # turn that is already due) or a promotion to priority (which is the spot gate,
  # a different mechanism). The line names `force_start` with its cost attached,
  # so the tool surface and the session page's Force button say the same thing.
  test "a queued turn names force_start as the only lever, and what it costs" do
    capsule = GoodJob::Process.create!(state: { "hostname" => "worker-1" })
    session = sessions(:waiting)
    GoodJob::Job.create!(queue_name: "agents", job_class: "AgentSessionJob",
      active_job_id: SecureRandom.uuid,
      serialized_params: { "job_class" => "AgentSessionJob", "arguments" => [ session.id ] })

    output = @tool.call("id" => session.id)

    assert_includes output, "Its turn is"
    assert_includes output, %(`action_session`'s "force_start")
    assert_includes output, "destroys another session's in-flight tool call"
    # Nothing is on a thread, so the preview degrades to the reason — the same
    # sentence the session page prints under the banner.
    assert_includes output, "Nothing to force"
  ensure
    GoodJob::Job.delete_all
    GoodJob::Process.delete_all
  end

  # And when there IS a turn to stop, the line names it, so the agent can decide
  # on a session rather than on a rule — and pin the call to it.
  test "a queued turn names the session force_start would stop, and how to pin the call to it" do
    capsule = GoodJob::Process.create!(state: { "hostname" => "worker-1" })
    victim = Session.create!(git_root: "https://github.com/t/r.git", prompt: "x", status: :running,
      session_id: "cli-victim", scheduling_class: SessionGenesis::PRIORITY)
    GoodJob::Job.create!(queue_name: "agents", job_class: "AgentSessionJob",
      active_job_id: SecureRandom.uuid, performed_at: 3.minutes.ago, locked_at: 3.minutes.ago,
      locked_by_id: capsule.id,
      serialized_params: { "job_class" => "AgentSessionJob", "arguments" => [ victim.id ] })
    session = sessions(:waiting)
    GoodJob::Job.create!(queue_name: "agents", job_class: "AgentSessionJob",
      active_job_id: SecureRandom.uuid,
      serialized_params: { "job_class" => "AgentSessionJob", "arguments" => [ session.id ] })

    output = nil
    RunningTurns.stub(:worker_slots, 1) { output = @tool.call("id" => session.id) }

    assert_includes output, "Right now that would stop session #{victim.id} (priority, its turn started 3 minutes ago)"
    assert_includes output, "`expected_victim_id: #{victim.id}`"
  ensure
    GoodJob::Job.delete_all
    GoodJob::Process.delete_all
  end
end
