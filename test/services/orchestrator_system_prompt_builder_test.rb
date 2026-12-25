require "test_helper"
require "mocha/minitest"

class OrchestratorSystemPromptBuilderTest < ActiveSupport::TestCase
  setup do
    @session = sessions(:active_session)
    @session.update!(
      session_id: "test-session-uuid-123",
      repository_name: "test-repo",
      branch: "main",
      subdirectory: nil
    )

    # Pin the scratch base so the durable-scratch prompt line (and the byte-golden
    # snapshot below) is deterministic regardless of the runner's HOME/clones dir.
    # The value mirrors the natural production path (HOME=/home/rails).
    @original_scratch_dir = ENV["AGENT_SCRATCH_DIR"]
    ENV["AGENT_SCRATCH_DIR"] = "/home/rails/.zimmer/session-scratch"

    # The session URL now resolves through AppUrl, which reads ZIMMER_LOCAL_BASE_URL
    # in the test env. Clear it so the localhost-based assertions and the byte-golden
    # snapshot are deterministic even if a runner has it exported; individual tests
    # that need a custom host set and restore it themselves.
    @original_local_base_url = ENV.delete("ZIMMER_LOCAL_BASE_URL")
  end

  teardown do
    if @original_scratch_dir.nil?
      ENV.delete("AGENT_SCRATCH_DIR")
    else
      ENV["AGENT_SCRATCH_DIR"] = @original_scratch_dir
    end

    ENV["ZIMMER_LOCAL_BASE_URL"] = @original_local_base_url if @original_local_base_url
  end

  test "a session its trigger will archive is told that only rest_in_needs_input keeps it open" do
    heading = "## Zimmer Archives This Session When It Is Done"
    trigger = triggers(:enabled_slack_trigger)
    @session.merge_metadata!("trigger_id" => trigger.id)
    assert_not_includes OrchestratorSystemPromptBuilder.build(session: @session), heading

    trigger.update!(archive_when_done: true)
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)
    assert_operator prompt.index(heading), :>, prompt.index("### 7. Session Lifecycle Management")
    assert_includes prompt, "does not keep this session open"
  end

  test "builds prompt with orchestrator context section" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "# Zimmer Context"
    assert_includes prompt, "You are facilitating an agent session within Zimmer"
    assert_includes prompt, "Environment: test"
    assert_includes prompt, "https://github.com/tadasant/zimmer-catalog"
  end

  test "builds prompt with session information" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "## Session Information"
    assert_includes prompt, "Session ID: #{@session.id}"
    assert_includes prompt, "Session URL: http://localhost:3000/sessions/#{@session.id}"
    assert_includes prompt, "Repository: test-repo"
    assert_includes prompt, "Branch: main"
  end

  test "session URL is resolved from the base-URL secret, not a hardcoded host" do
    original = ENV["ZIMMER_LOCAL_BASE_URL"]
    ENV["ZIMMER_LOCAL_BASE_URL"] = "https://my-zimmer.internal"

    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    # The concrete session URLs (as opposed to the illustrative example in the
    # "Always Link" principle) must follow the configured host.
    assert_includes prompt, "Session URL: https://my-zimmer.internal/sessions/#{@session.id}"
    assert_includes prompt, "The user can see your session progress at https://my-zimmer.internal/sessions/#{@session.id}"
  ensure
    if original.nil?
      ENV.delete("ZIMMER_LOCAL_BASE_URL")
    else
      ENV["ZIMMER_LOCAL_BASE_URL"] = original
    end
  end

  test "includes working directory when working_directory provided" do
    prompt = OrchestratorSystemPromptBuilder.build(
      session: @session,
      working_directory: "/tmp/test-clone-path"
    )

    assert_includes prompt, "Working directory: /tmp/test-clone-path"
  end

  test "includes durable scratch directory note steering agents away from /tmp" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "Durable scratch directory"
    assert_includes prompt, "$AO_SESSION_SCRATCH_DIR"
    assert_includes prompt, SessionScratchDirectory.path_for(@session.id)
    assert_includes prompt, "Do NOT use /tmp for cross-step state"
  end

  test "includes subdirectory when present" do
    @session.update!(subdirectory: "packages/core")

    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "Subdirectory: packages/core"
  end

  test "excludes subdirectory when not present" do
    @session.update!(subdirectory: nil)

    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    refute_includes prompt, "Subdirectory:"
  end

  test "includes MCP servers section when servers configured" do
    # MCP servers are stored as string names that must exist in the catalog
    # Use the fixture values which should already have valid servers
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    # The active_session fixture has MCP servers configured
    if @session.mcp_servers.present?
      assert_includes prompt, "## MCP Servers"
    end
  end

  test "excludes MCP servers section when no servers configured" do
    @session.update!(mcp_servers: [])

    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    refute_includes prompt, "## MCP Servers"
  end

  test "includes operating principles section" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "## Operating Principles"
    assert_includes prompt, "These principles govern how every agent operates"
  end

  test "includes human-approved git changes principle" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "### 1. Human-Approved Git Changes"
    assert_includes prompt, "Pull requests are the primary human review gate"
    assert_includes prompt, "must NOT merge PRs on your own unless the user explicitly requests it"
  end

  test "includes agent root scope discipline principle" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "### 2. Agent Root Scope Discipline"
    assert_includes prompt, "only modify files within that subdirectory"
    assert_includes prompt, "mechanical reference-only changes"
    assert_includes prompt, "File a GitHub issue"
    assert_includes prompt, "stricter scope rules that take precedence"
  end

  test "includes remote execution environment principle" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "### 3. Remote Execution Environment"
    assert_includes prompt, "sessions run on remote servers, not on the user's local machine"
    assert_includes prompt, "has no access to the agent's filesystem"
    assert_includes prompt, "Bias toward inline content"
    assert_includes prompt, "show them directly in your conversation text"
    assert_includes prompt, "File paths as context, not delivery"
    assert_includes prompt, "Remote filesystem MCP servers are optional"
    assert_includes prompt, "Never instruct the user to open a local file"
    assert_includes prompt, "surface it in the conversation"
  end

  test "remote execution environment principle requires returning a signed URL verbatim" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "Return the URL the tool gave you, verbatim",
      "expected the principle to name verbatim-return of the URL the tool returned"
    assert_includes prompt, "the query string is the credential",
      "expected the principle to explain why the query string cannot be altered"
    assert_includes prompt, "[text](url)",
      "expected the principle to prescribe a link form nothing can be glued onto"
    assert_includes prompt, "curl -sSL -o /dev/null -w '%{http_code}'",
      "expected the principle to give the fetch-before-you-send check"
  end

  test "remote execution environment principle explains a 403 on a signed URL" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "A 403 on such a link is about the signature, not the store",
      "expected the principle to name the correct first hypothesis for a 403"
    assert_includes prompt, "`AccessDenied` means the query string is missing or the link has expired",
      "expected the principle to name the AccessDenied error code and its cause"
    assert_includes prompt, "`SignatureDoesNotMatch` means characters were added or removed",
      "expected the principle to name the SignatureDoesNotMatch error code and its cause"
    assert_includes prompt, "Do not report an artifact-store outage until a full, unmodified URL has been fetched and failed",
      "expected the principle to bar escalating a 403 as an artifact-store outage"
  end

  test "includes liberal MCP server usage principle" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "### 4. Liberal MCP Server Usage"
    assert_includes prompt, "Do not hesitate to use the tools you have been provisioned with"
    assert_includes prompt, "security-abusive"
  end

  test "principle 4 instructs agents to prefer MCP over CLI tooling" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "Prefer MCP over CLI tooling",
      "expected the prompt to explicitly call out the MCP-over-CLI preference"
    assert_includes prompt, "pre-configured with credentials",
      "expected the prompt to explain why MCP is preferred (pre-credentialed)"
    assert_includes prompt, "spawning sub-sessions",
      "expected the prompt to extend the MCP-over-CLI preference to sub-session provisioning"
  end

  test "includes feature branch discipline principle" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "### 5. Feature Branch Discipline"
    assert_includes prompt, "Always work on a feature branch, never directly on `main`, unless the user explicitly asks"
  end

  test "includes expected operations SLAs" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "### 6. Expected Operations"
    assert_includes prompt, "normal operational expectations"
    assert_includes prompt, "Session spawning"
    assert_includes prompt, "start running within about a minute"
    assert_includes prompt, "Transient failure recovery"
    assert_includes prompt, "Stuck sessions"
    assert_includes prompt, "Process shutdown"
    assert_includes prompt, "no extended grace period"
  end

  test "includes session lifecycle management principle" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "### 7. Session Lifecycle Management"
    assert_includes prompt, "**Self-archival is the completion signal.**"
    assert_includes prompt, "\"The user will want to read this\" is not a reason to stay in `needs_input`"
    assert_includes prompt, "these are the only sanctioned reasons for it:"
    assert_includes prompt, "goal or a skill gives you explicit archiving instructions, follow those"
  end

  test "session lifecycle principle enumerates the five sanctioned needs_input reasons" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "You lacked the authorization scope or the tools to finish the job"
    assert_includes prompt, "You opened a PR and its merge disposition is unsettled"
    assert_includes prompt, "A human invoked this session — or the router above it — specifically to explore something or answer a question"
    assert_includes prompt, "RARE — you hit an ambiguity that is both too dangerous and too irreversible"
    assert_includes prompt, "It is not an escape hatch for \"I wasn't sure.\""
    assert_includes prompt, "The human still has to act on your deliverable outside Zimmer"
  end

  # A session built a document the operator had to send on, then archived
  # straight after a tool call without posting its report: nothing was left on
  # the action queue to remind them. A deliverable the human must act on outside
  # Zimmer is a reason to rest in needs_input; one they only need to read is not.
  test "a deliverable the human must act on outside Zimmer is a sanctioned needs_input reason" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)
    reason_five = prompt[/^5\. \*\*The human still has to act on your deliverable outside Zimmer\.\*\*.*?$/]

    assert reason_five.present?, "could not isolate reason 5 from the lifecycle section"
    assert_includes reason_five, "stay in `needs_input`"
    assert_includes reason_five, "an archived session reminds nobody"
    assert_includes reason_five, "which is still not a reason"
    assert_includes prompt, "\"The user will want to read this\" is not a reason to stay in `needs_input`"
    assert_includes prompt, "A deliverable the human still has to act on is not read-only; that is reason 5."
  end

  test "self-archive requires posting the final report first" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "Post your final report before you archive."
    assert_includes prompt, "never archive straight after a tool call with nothing said"
  end

  # A session rested in needs_input saying "nothing else is left to wait on" while
  # four sessions its child had spawned were still working toward PRs. Reason 3
  # holds only once the answer exists; in-flight descendants are a machine wait,
  # and the "both" case keeps its watcher armed.
  test "in-flight descendants are a machine wait, not a reason to rest in needs_input" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)
    reason_three = prompt[/^3\. \*\*A human invoked this session.*?$/]
    machine_wait = prompt[/^- \*\*Waiting on a machine\.\*\*.*?$/]

    assert reason_three.present?, "could not isolate reason 3 from the lifecycle section"
    assert machine_wait.present?, "could not isolate the machine-wait bullet"
    assert_includes reason_three, "This reason also starts only once the answer exists"
    assert_includes reason_three, "leave your wake on that session armed (no `cancel_wakes`)"
    assert_includes machine_wait, "a peer or child session finishing — including sessions your children spawned"
    assert_includes machine_wait, "If nothing is actionable for a human until that session finishes, do not park"
    assert_includes machine_wait, "A child others are waiting on reports to its parent with `message_parent` when it finishes"
  end

  # Four sessions parked under reason 3 after answering a question, but each answer
  # sent the human to reply in a different session — three of them to the same one.
  # He answered there, and the four sat in the action queue holding nothing. Reason 3
  # holds only while the human's next action is in this session; answers that all
  # point at one session count as one ask.
  test "reason 3 holds only while the human's next action is in this session" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)
    reason_three = prompt[/^3\. \*\*A human invoked this session.*?$/]
    one_session = prompt[/^\*\*Exactly one session per human-initiated goal stays unarchived\.\*\*.*?$/]

    assert reason_three.present?, "could not isolate reason 3 from the lifecycle section"
    assert one_session.present?, "could not isolate the one-session-per-goal rule"
    assert_includes reason_three, "This reason holds only while the human's next action happens in this session"
    assert_includes reason_three, "If your answer sends them to reply, approve or decide in another session that is still waiting on them, that session already holds the ask"
    assert_includes reason_three, "report to your parent if you have one, and archive"
    assert_includes reason_three, "An answer a Live Mode assistant has already read back to the person on the call, and that asks nothing more of them here, has been delivered"
    # The narrowing must not remove the core case.
    assert_includes reason_three, "A session whose own written answer is the deliverable, with nothing else holding the ask, still rests here"
    assert_includes one_session, "When several sessions' answers all send the human to the same session, they are one goal: that session is the one that stays, and the others archive"
  end

  # Reason 1 used to offer two exits — do it yourself, or report to a parent — and
  # presented missing scope as terminal. A session that could have spawned the root
  # owning the fix parked instead, four times, while an alert kept firing (#859).
  # The assertions run against reason 1's own text, not the whole prompt: the
  # neighbouring principle 8 says something similar about reporting upward, and the
  # point of this test is that the precondition sits on the *parking* route.
  test "reason 1 requires checking and spawning before a session parks on missing scope" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)
    reason_one = prompt[/^1\. \*\*You lacked the authorization scope.*?$/]

    assert reason_one.present?, "could not isolate reason 1 from the lifecycle section"
    # A spawnable root is a third condition on the reason itself, not a footnote to it.
    assert_includes reason_one, "and no root you could spawn that has it"
    # The claim has to be verified, not assumed.
    assert_includes reason_one, "an unverified \"only a human has this access\" is an assumption, not a finding"
    # Spawning the root that has the scope is the exit reason 1 omitted.
    assert_includes reason_one, "spawn the root that does have the scope"
    # A ladder, not a sequence: spawning ends the session's part rather than preceding a park.
    assert_includes reason_one, "Spawn, report, park: take the first one open to you"
    assert_includes reason_one, "Spawning is an ending"
  end

  # The section's own worked example modelled the unverified claim the reason above
  # forbids ("I don't have the GCP IAM scope"), which is the assumption, not the check.
  test "the worked example for naming reason 1 models the check rather than an assumption" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)
    naming_rule = prompt[/^If none of those apply, archive\..*?$/]

    assert naming_rule.present?, "could not isolate the name-your-reason rule from the lifecycle section"
    assert_includes naming_rule, "no root I can reach or spawn has the GCP IAM scope to grant this"
  end

  test "session lifecycle principle bounds the queue to one session per human-initiated goal" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "**Exactly one session per human-initiated goal stays unarchived.**"
    assert_includes prompt, "usually the router, if it is still orchestrating the sessions below it"
    assert_includes prompt, "if the router archived itself and handed the work to a child"
  end

  test "a PR session is told the merge message is its archive signal" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "tells you when the PR merges, and *that message is your signal to archive*"
    assert_includes prompt, "A merge gate that holds the PR means no message arrives until a human merges it"
    # The PR has to be carved out of "waiting on a machine", or the two rules collide.
    assert_includes prompt, "The one exception is reason 2 above, and it is narrower than it looks: a PR the merge gate has *held*"
    assert_includes prompt, "A PR nobody has rated yet is an ordinary machine wait — sleep on it"
    # Reason 2 has to outrank the one-session rule, or a router with several PR children
    # gets contradictory instructions.
    assert_includes prompt, "Reason 2 outranks this rule"

    # A PR the transcript hook never captured can never produce a merge message, so the
    # session would wait forever. It needs a stated way out.
    assert_includes prompt, "**Zimmer never recorded a PR URL for this session**"
    assert_includes prompt, "put the PR URL in your final message and archive rather than waiting forever"
    assert_includes prompt, "the PR was closed without merging (the work is over)"
    assert_includes prompt, "find your PR already merged, archive then"
  end

  # Reason 2 says *that* a PR session holds the work; the `open-pr` skill's terminal
  # steps say *how*. When this paragraph spelled the how out itself as "stays in
  # `needs_input` while that PR is open", a session that had not loaded the skill read
  # a positive instruction to park while the merge gate was still only rating the PR —
  # an action-queue slot claimed while nothing yet needed a human.
  test "reason 2 defers the how-to-rest to the open-pr skill instead of parking straight away" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "*How* you hold it is the `open-pr` skill's terminal steps, not this rule"
    assert_includes prompt, "a PR merely waiting for the merge gate to rate it is a machine wait"
    assert_includes prompt, "schedule a bounded self-wake and end the turn in `waiting`"
    assert_includes prompt, "merged, or closed unmerged, means archive"
    assert_includes prompt,
      "a fresh merge-gate `HELD` verdict, a label that has come off, a spent wake budget, " \
      "or a PR state you could not read means come to rest in `needs_input`"
    assert_includes prompt, "a PR still open and unrated means sleep again"
    assert_includes prompt, "Sleeping and stopping are the same holding pattern"

    # A gate *hold* is the one PR state that is a genuine human handoff, so the queue
    # is right there — the distinction the old blanket "stay in the queue" flattened.
    assert_includes prompt, "a PR the gate has held is a human handoff, not a machine wait"

    # A session with no skill and no way to schedule a wake still needs a stated ending.
    assert_includes prompt, "If the `open-pr` skill is not available to you"
    # A vendored copy of the skill that predates its terminal steps is "available" and still
    # leaves the session with no stated ending, so the fallback has to name it.
    assert_includes prompt, "a copy of it that has no terminal steps"
    assert_includes prompt, "come to rest in `needs_input` holding the PR instead; that is the fallback, not a failure"

    # Neither may reason 2 lose what it already got right.
    assert_includes prompt, "Do not merge your own PR, and do not archive yet — the archive-early cases below are the only exceptions"
  end

  test "reason 2 no longer tells a PR session to park for the whole time the PR is open" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    refute_includes prompt, "stays in `needs_input` while that PR is open",
      "reason 2 must not instruct a session to park while the merge gate is still only rating the PR"
    refute_includes prompt, "an open PR parks you",
      "the waiting-on-a-machine carve-out must not re-assert the parking rule reason 2 dropped"
    refute_includes prompt, "which is exactly the point — you stay in the queue for that human",
      "the queue belongs to a PR the gate has *held*, not to every open PR"
    refute_includes prompt, "that parks a *finished* PR",
      "the blocked-by-a-session carve-out must not describe reason 2 as parking either"
  end

  # Principle 8 sends two different things to two different homes, and the
  # distinction is the whole point of the 2026-09-04 rewrite: a goal THIS session
  # cannot reach goes to its parent and is never an issue, while something noticed
  # in passing is an inline note unless it clears the incident bar. A prompt that
  # drifted back to "file it and keep going" would restore the posture the clamp
  # retired, and would outrank the filing skill for every session in the fleet.
  test "principle 8 routes a wrong-scope goal to the parent, and files only over the incident bar" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "### 8. Write Down What You Cannot Fix Here — Rarely as an Issue"

    # The dispatch half: the mechanism is named, and filing is ruled out for it.
    assert_includes prompt, "`action_session` with `message_parent` on the self-session MCP server"
    assert_includes prompt, "`reason: \"wrong_scope\"` or `\"missing_tools\"`"
    assert_includes prompt, "**This is never an issue.**"
    assert_includes prompt, "**Never fall back to filing an issue.**"

    # The noticed-in-passing half: the bar, and the note that replaces the issue.
    assert_includes prompt, "could cause an **incident** later"
    assert_includes prompt, "⟨somebody outside this session⟩ is the one who notices"
    assert_includes prompt, "a future agent session would waste work"
    assert_includes prompt, "The cap is one issue per session and the expected number is zero."
    assert_includes prompt, "`## Noticed, not filed`"

    # What survived the rewrite, because it is about how to file well rather than
    # about whether to.
    assert_includes prompt, "a stale assumption your PR does not reach"
    assert_includes prompt, "file against the repository that owns the defect"
    assert_includes prompt, "Do not stall your own task to do it"

    refute_includes prompt, "**File a GitHub issue about it and keep going.**",
      "the unconditional filing instruction is the posture the incident bar replaced"
  end

  test "session lifecycle principle rejects the four non-reasons for parking" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "Four things that look like reasons to park and are not:"
    assert_includes prompt, "None of those is a human."
    assert_includes prompt, "Sleep on a wake-up trigger and come back to it"
    assert_includes prompt, "re-check the real state of the PR, issue, or task"
    assert_includes prompt, "Your own transcript is not the record of last resort"
  end

  # A blocker somebody else is already fixing is the machine wait agents miss: it
  # looks like a handoff ("main is broken, it's yours once it's fixed"), so the
  # generic "waiting on a machine" bullet did not bind and sessions escalated.
  test "a blocker another session is already fixing is named as a machine wait, not a handoff" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "**A blocker that is already somebody else's job.**"
    assert_includes prompt, "Red CI on `main` from a failure unrelated to your diff",
      "expected the canonical tell — an unrelated failure on the base branch — to be named"
    assert_includes prompt, "the costume of a human handoff",
      "expected the prompt to explain why this case gets escalated despite being a machine wait"
  end

  # Reason 2 holds a session on a finished PR, so without this carve-out the two
  # rules collide on exactly the case that motivated the bullet: a PR that is
  # not green because its base is red.
  test "the blocked-by-a-session rule is reconciled with reason 2's open-PR holding" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "Reason 2 does not cover it: that holds a *finished* PR awaiting a merge decision"
  end

  test "the blocked-by-a-session rule tells the agent to search for the session working the blocker" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "**Look before you escalate.**"
    assert_includes prompt, "`quick_search_sessions`",
      "expected the search tool to be named so the agent can actually go looking"
    # quick_search_sessions lives in the `sessions` tool group, which is not part
    # of the self_session set injected into every session — that caveat is stated
    # so the step does not dead-end. And the prompt must not tell the agent the
    # tool matches titles only: `query` reaches custom_metadata, which is where a
    # router-spawned session carries its tracking issue, so the exact search is the
    # one to run first (#683).
    assert_includes prompt, "if you have a sessions-scoped MCP server"
    assert_not_includes prompt, "matches titles only"
    assert_includes prompt, "its `query` reaches `custom_metadata` as well as titles, so search the blocker's issue URL or number before scanning the board"
    assert_includes prompt, "check the tracking issue for a linked session or PR"
  end

  test "the blocked-by-a-session rule asks for all three state wakes in one call, plus a deadline backstop" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "one `wake_me_up_when_session_changes_state` call on that session with"
    # One call over the SET of events, not three calls: the tool takes event_names,
    # builds one trigger with a condition per event, and so leaves one row to
    # re-register instead of three.
    assert_includes prompt, %(event_names: ["session_archived", "session_needs_input", "session_failed"])
    assert_includes prompt, "That is two calls, and two rows"
    # A clean finish self-archives without ever passing through needs_input, so a
    # lone needs_input wake never fires — the reason all three are required.
    assert_includes prompt, "a clean finish self-archives without passing through `needs_input`"
    assert_includes prompt, "plus a `wake_me_up_later` deadline as a backstop"
    # Trigger#hold_wake_group! keys on last_session_id — the requester's
    # own wakes are the ones destroyed, not the watched session's.
    assert_includes prompt, "A fired one-time wake still destroys your other one-time wakes"
    assert_includes prompt, "re-register both every round"
    assert_includes prompt, "a wake means re-poll and decide, not that anyone finished"
  end

  test "the blocked-by-a-session rule bounds the wait and names the honest escalation" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    # Resuming the work is the point — waking up is not the finish line.
    assert_includes prompt, "When the blocker clears, finish your own job: re-run CI against the fixed base",
      "expected the agent to be told to resume its own work once the blocker clears"
    assert_includes prompt, "still blocked after ~3 hours",
      "expected a concrete upper bound so the wait is not open-ended"
    assert_includes prompt, "\"Somebody else's fix is in flight\" is not an escalation; " \
      "\"nobody is on it and I can't change that\" is."
  end

  # The heading counts the bullets, so adding a fifth without renumbering leaves
  # the prompt lying to every session. The golden fixture would happily absorb
  # that, so assert the word against the actual bullet count.
  test "the non-reasons heading counts the bullets that follow it" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    list = prompt[/^(\w+) things that look like reasons to park and are not:\n\n((?:- \*\*.+\n)+)/]
    refute_nil list, "expected the non-reasons list to be found"

    counted = Regexp.last_match(1)
    bullets = Regexp.last_match(2).lines.count

    assert_equal 4, bullets, "expected four non-reasons-to-park bullets"
    assert_equal "Four", counted,
      "the heading says #{counted.inspect} but #{bullets} bullets follow it"
  end

  test "session lifecycle principle scopes the Slack #updates rule to sessions with a Slack server" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "belong in a Slack channel, not in the action queue"
    assert_includes prompt, "only actionable if your session has a Slack MCP server and the deployment has a channel for it"
    assert_includes prompt, "Never park a session purely so that it gets read."
  end

  test "includes always-link-PRs-and-sessions principle" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "### 9. Always Link PRs and Zimmer Sessions"
    assert_includes prompt, "https://github.com/tadasant/zimmer-catalog/pull/",
      "expected the principle to show an example GitHub PR URL"
    assert_includes prompt, "https://zimmer.example.com/sessions/",
      "expected the principle to show an example Zimmer session URL"
    assert_includes prompt, "every time",
      "expected the principle to emphasize linking on every mention, not just first"
    assert_includes prompt, "mobile",
      "expected the rationale to mention mobile users (the motivating context)"
  end

  test "operating principles appear before guidelines in prompt" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    principles_index = prompt.index("## Operating Principles")
    guidelines_index = prompt.index("## Zimmer Guidelines")

    assert principles_index < guidelines_index,
      "Operating Principles should appear before Zimmer Guidelines"
  end

  test "includes guidelines section" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "## Zimmer Guidelines"
    assert_includes prompt, "session may have a goal"
    assert_includes prompt, "Your work is being tracked"
    assert_includes prompt, "CLAUDE.md instructions"
  end

  test "includes inline planning guideline that prohibits EnterPlanMode" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "NEVER use the `EnterPlanMode` or `ExitPlanMode` tools"
    assert_includes prompt, "Always plan inline"
    assert_includes prompt, "plan mode causes sessions to get stuck"
  end

  test "includes guideline prohibiting /schedule follow-up offers" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "Don't offer `/schedule` follow-ups",
      "expected the prompt to override the base Claude Code prompt's /schedule offer"
    assert_includes prompt, "overrides the base Claude Code prompt",
      "agent should know this overrides the base prompt's instruction"
  end

  test "/schedule guideline points at the Zimmer-native wake tools as alternatives" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "wake_me_up_when_session_changes_state",
      "expected wake_me_up_when_session_changes_state to be surfaced as an alternative to /schedule"
    assert_includes prompt, "wake_me_up_later",
      "expected wake_me_up_later to be surfaced as an alternative to /schedule"
    assert_includes prompt, "Spawn a fresh Zimmer session",
      "expected spawning a fresh Zimmer session to be surfaced as an alternative to /schedule"
    assert_includes prompt, "@latest",
      "expected the @latest MCP refresh insight to be surfaced so agents understand why a fresh session works"
  end

  test "includes remote filesystem MCP server guideline" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "remote filesystem MCP server is available, use it to share files with the user"
    assert_includes prompt, "see the Remote Execution Environment principle"
    assert_includes prompt, "return the URL it gives you verbatim"
  end

  test "includes autonomy over clarifying questions guideline" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "avoid asking the user clarifying questions"
    assert_includes prompt, "make your best assumptions and prioritize autonomy"
  end

  test "names AskUserQuestion as blocked alongside the clarifying-questions guideline" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "`AskUserQuestion` tool is blocked at the tool layer",
      "expected the prompt to explicitly call out the now-blocked AskUserQuestion tool"
    assert_includes prompt, "interactive prompts stall autonomous sessions",
      "expected the prompt to explain why AskUserQuestion is blocked"
  end

  test "includes autonomous problem-solving guidance" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "## Autonomous Problem-Solving"
    assert_includes prompt, "figuring things out autonomously"
    assert_includes prompt, "missing secret, credential, or configuration"
    assert_includes prompt, "request user assistance promptly"
    # Verify the session URL is included in the blocker notification guidance
    assert_includes prompt, "user can see your session progress at http://localhost:3000/sessions/#{@session.id}"
  end

  test "handles session without optional fields" do
    # Note: branch is a required field in the Session model, so we can't set it to nil
    # We test other optional fields being nil
    @session.update!(
      session_id: nil,
      repository_name: nil,
      mcp_servers: []
    )

    # Should not raise
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "# Zimmer Context"
    # Session ID and URL are always present (using database ID)
    assert_includes prompt, "Session ID: #{@session.id}"
    assert_includes prompt, "Session URL:"
    refute_includes prompt, "Repository:"
    refute_includes prompt, "## MCP Servers"
  end

  test "includes dynamic skills and MCP servers guidance" do
    prompt = OrchestratorSystemPromptBuilder.build(session: @session)

    assert_includes prompt, "## Dynamic Skills and MCP Servers"
    assert_includes prompt, ".claude/skills/"
    assert_includes prompt, "copied from a centralized catalog"
    assert_includes prompt, ".mcp.json"
    assert_includes prompt, "Treat both as read-only runtime resources"
  end

  test "class method delegates to instance" do
    prompt1 = OrchestratorSystemPromptBuilder.build(session: @session, working_directory: "/test")

    builder = OrchestratorSystemPromptBuilder.new(session: @session, working_directory: "/test")
    prompt2 = builder.build

    assert_equal prompt1, prompt2
  end

  # ===== PER-RUNTIME SNAPSHOT TESTS =====
  #
  # The orchestrator system prompt is composed of runtime-agnostic sections plus
  # a per-runtime contribution (RuntimePromptContribution). These tests pin the
  # Claude output to a checked-in golden fixture so the per-runtime refactor
  # cannot silently change the prompt Claude sessions actually receive.

  GOLDEN_FIXTURE = "claude_orchestrator_system_prompt.txt"

  # A fully-deterministic session matching the values used to generate the
  # golden fixture. Built in-memory (not from a DB fixture) so the prompt is
  # byte-stable regardless of auto-assigned fixture IDs.
  def deterministic_session
    Session.new(
      id: 4242,
      prompt: "test",
      branch: "main",
      repository_name: "tadasant/zimmer-catalog",
      subdirectory: "agents/agent-orchestrator",
      mcp_servers: [ "agent-orchestrator-prod-sessions", "agent-orchestrator-prod-self-session" ],
      agent_runtime: "claude_code"
    )
  end

  test "Claude prompt is byte-identical to the golden snapshot (no runtime specified)" do
    golden = file_fixture(GOLDEN_FIXTURE).read

    prompt = OrchestratorSystemPromptBuilder.build(
      session: deterministic_session,
      working_directory: "/home/rails/clone/path"
    )

    assert_equal golden.bytesize, prompt.bytesize,
      "prompt byte length drifted from the golden snapshot"
    assert_equal golden.b, prompt.b,
      "default (Claude) prompt diverged from the golden snapshot — the per-runtime " \
      "refactor must not change the prompt Claude sessions receive"
  end

  test "explicit claude runtime produces the same byte-identical snapshot" do
    golden = file_fixture(GOLDEN_FIXTURE).read

    prompt = OrchestratorSystemPromptBuilder.build(
      session: deterministic_session,
      working_directory: "/home/rails/clone/path",
      runtime: "claude"
    )

    assert_equal golden.b, prompt.b
  end

  test "codex runtime drops Claude-specific tool guidance" do
    prompt = OrchestratorSystemPromptBuilder.build(
      session: deterministic_session,
      working_directory: "/home/rails/clone/path",
      runtime: "codex"
    )

    # Claude-specific tool guidance refers to tools Codex doesn't have.
    refute_includes prompt, "EnterPlanMode",
      "EnterPlanMode guidance is Claude-specific and should not leak to other runtimes"
    refute_includes prompt, "/schedule",
      "/schedule guidance is Claude-specific and should not leak to other runtimes"
    refute_includes prompt, "AskUserQuestion",
      "AskUserQuestion guidance is Claude-specific and should not leak to other runtimes"
  end

  test "codex runtime still includes the shared Zimmer principles" do
    prompt = OrchestratorSystemPromptBuilder.build(
      session: deterministic_session,
      working_directory: "/home/rails/clone/path",
      runtime: "codex"
    )

    # Runtime-agnostic content must remain for every runtime.
    assert_includes prompt, "## Operating Principles"
    assert_includes prompt, "### 1. Human-Approved Git Changes"
    assert_includes prompt, "## Zimmer Guidelines"
    assert_includes prompt, "avoid asking the user clarifying questions — make your best assumptions and prioritize autonomy."
    assert_includes prompt, "## Autonomous Problem-Solving"
    assert_includes prompt, "## Dynamic Skills and MCP Servers"
    assert_includes prompt, "Return the URL the tool gave you, verbatim",
      "signed-URL handling is runtime-agnostic and must reach Codex sessions too"
    assert_includes prompt, "A 403 on such a link is about the signature, not the store",
      "signed-URL handling is runtime-agnostic and must reach Codex sessions too"
  end

  test "codex runtime swaps CLAUDE.md references for AGENTS.md" do
    prompt = OrchestratorSystemPromptBuilder.build(
      session: deterministic_session,
      working_directory: "/home/rails/clone/path",
      runtime: "codex"
    )

    assert_includes prompt, "following any AGENTS.md instructions in the repository"
    assert_includes prompt, "Domain-specific AGENTS.md files may impose stricter scope rules"
    refute_includes prompt, "CLAUDE.md",
      "Codex sessions read project instructions from AGENTS.md, not CLAUDE.md"
  end

  test "codex runtime includes its sandbox guidance and native resource paths" do
    prompt = OrchestratorSystemPromptBuilder.build(
      session: deterministic_session,
      working_directory: "/home/rails/clone/path",
      runtime: "codex"
    )

    assert_includes prompt, "Work within the Codex sandbox"
    assert_includes prompt, ".agents/skills/"
    assert_includes prompt, ".codex/config.toml"
    refute_includes prompt, ".claude/skills/"
  end

  CODEX_GOLDEN_FIXTURE = "codex_orchestrator_system_prompt.txt"

  test "Codex prompt is byte-identical to the golden snapshot" do
    golden = file_fixture(CODEX_GOLDEN_FIXTURE).read

    prompt = OrchestratorSystemPromptBuilder.build(
      session: codex_deterministic_session,
      working_directory: "/home/rails/clone/path",
      runtime: "codex"
    )

    assert_equal golden.bytesize, prompt.bytesize,
      "Codex prompt byte length drifted from the golden snapshot"
    assert_equal golden.b, prompt.b,
      "Codex prompt diverged from the golden snapshot"
  end

  def codex_deterministic_session
    session = deterministic_session
    session.agent_runtime = "codex"
    session
  end
  # ===== MCP APPROVAL GATE =====
  #
  # An MCP reveal that comes back redacted has to mean something the agent can act
  # on. When the approval endpoint is up, that is a denial; when it is down, it is
  # nothing at all — and an agent told otherwise goes looking for the value by
  # another route, which is what actually happened.

  test "MCP section explains that a redacted value is the gate's answer" do
    ElicitationEndpoint.stubs(:unreachable?).returns(false)

    prompt = OrchestratorSystemPromptBuilder.build(session: @session, working_directory: "/home/rails/clone/path")

    assert_includes prompt, "that is the gate's answer"
    refute_includes prompt, "The MCP approval gate is currently broken"
  end

  test "MCP section warns loudly when the approval endpoint is unreachable" do
    ElicitationEndpoint.stubs(:unreachable?).returns(true)
    ElicitationEndpoint.stubs(:status).returns({
      "reachable" => false,
      "detail" => "SocketError: getaddrinfo failed",
      "url" => "http://zimmer/api/v1/elicitations",
      "checked_at" => "2026-07-31T12:00:00Z"
    })

    prompt = OrchestratorSystemPromptBuilder.build(session: @session, working_directory: "/home/rails/clone/path")

    assert_includes prompt, "The MCP approval gate is currently broken"
    assert_includes prompt, "http://zimmer/api/v1/elicitations"
    assert_includes prompt, "SocketError: getaddrinfo failed"
    assert_includes prompt, "not a denial"
    assert_includes prompt, "Do NOT obtain the value by"
  end

  test "no approval gate guidance at all when the session has no MCP servers" do
    ElicitationEndpoint.stubs(:unreachable?).returns(true)
    ElicitationEndpoint.stubs(:status).returns({ "reachable" => false, "detail" => "d", "url" => "u", "checked_at" => "t" })
    @session.update!(mcp_servers: [])

    prompt = OrchestratorSystemPromptBuilder.build(session: @session, working_directory: "/home/rails/clone/path")

    refute_includes prompt, "approval gate"
  end

  test "with push off, a session is told to DM the operator once and rest; with push on, nothing changes" do
    %w[claude codex].each do |runtime|
      refute_includes OrchestratorSystemPromptBuilder.build(session: @session, runtime: runtime), "send_operator_dm"
    end

    AppSetting.editable.update!(push_notifications_enabled: false)
    %w[claude codex].each do |runtime|
      prompt = OrchestratorSystemPromptBuilder.build(session: @session, runtime: runtime)
      section = prompt[/## Reaching the Operator.*?(?=\n## )/m]
      assert_includes section, "one Slack DM with `send_operator_dm`"
      assert_includes section, "Do not DM about progress, finished work, or a PR waiting on the merge gate"
      assert_includes section, "rest in `needs_input`"
      assert_includes section, "at most 60 words for one decision, 120 in total for several, not counting URLs"
      refute_includes section, "Tadas"
      refute_includes prompt, "send_push_notification"
    end
  end
end
