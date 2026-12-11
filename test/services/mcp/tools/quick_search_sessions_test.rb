# frozen_string_literal: true

require "test_helper"
require "mocha/minitest"


class Mcp::Tools::QuickSearchSessionsTest < ActiveSupport::TestCase
  setup do
    @tool = Mcp::Tools::QuickSearchSessions.new(context: Mcp::Context.new(tool_groups: "sessions"))
  end

  def create_transcript_session(title:, said:, created_at: Time.current)
    Session.create!(
      title: title, prompt: "prompt", git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code", status: :needs_input, created_at: created_at,
      transcript: [ { "type" => "assistant", "message" => { "role" => "assistant", "content" => said } } ]
    )
  end

  test "id returns the single matching session" do
    session = sessions(:router_child_running)

    output = @tool.call("id" => session.id)

    assert_includes output, "## Session Found"
    assert_includes output, "### Configure Hatchbox deployment (ID: #{session.id})"
    assert_includes output, "- **Status:** running"
    assert_includes output, "- **Agent Runtime:** claude_code"
  end

  # tadasant/zimmer#617: the caller that reads this list to decide what to restart
  # is the ranked fleet wake, and half of the parked population is not its to
  # touch. It should not have to spend a `get_session` detail read — or infer the
  # boundary from the scheduling class — to find that out.
  test "an auth-outage-parked row names the mechanism that wakes it" do
    parked = Session.create!(
      title: "Parked, priority", prompt: "prompt", git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code", status: :waiting, scheduling_class: SessionGenesis::PRIORITY,
      metadata: {
        "auth_outage_reason" => AuthOutageParkService::QUOTA_EXHAUSTED,
        "auth_outage_parked_at" => "2026-08-22T11:50:51Z"
      }
    )

    output = @tool.call("id" => parked.id)

    assert_includes output, "- **Parked on an auth outage** (`quota_exhausted`), " \
                            "woken by Zimmer's own auth-outage sweep"
    assert_includes output, "the fleet wake must not restart it"
  end

  test "a parked spot row names the fleet wake instead, and an unparked row says nothing" do
    parked = Session.create!(
      title: "Parked, spot", prompt: "prompt", git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code", status: :waiting, scheduling_class: SessionGenesis::SPOT,
      metadata: {
        "auth_outage_reason" => AuthOutageParkService::QUOTA_EXHAUSTED,
        "auth_outage_parked_at" => "2026-08-22T11:50:51Z"
      }
    )
    ordinary = Session.create!(
      title: "Not parked", prompt: "prompt", git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code", status: :waiting
    )

    assert_includes @tool.call("id" => parked.id), "woken by the ranked fleet wake"
    refute_includes @tool.call("id" => ordinary.id), "Parked on an auth outage"
  end

  test "unknown id raises a tool error" do
    error = assert_raises(Mcp::ToolError) { @tool.call("id" => 999_999) }
    assert_match(/Session not found/, error.message)
  end

  test "query matches on title" do
    output = @tool.call("query" => "Configure Hatchbox deployment")

    assert_includes output, "## Agent Sessions"
    assert_includes output, "Found 1 session(s) (page 1 of 1):"
    assert_includes output, "### Configure Hatchbox deployment (ID: #{sessions(:router_child_running).id})"
  end

  test "archived sessions are excluded unless show_archived, and the response says how many it held back" do
    hidden = @tool.call("query" => "Research deployment options")
    assert hidden.start_with?("No sessions found matching the specified criteria.")
    assert_includes hidden, "1 more archived session(s) match and are not shown"
    assert_includes hidden, "show_archived: true"

    output = @tool.call("query" => "Research deployment options", "show_archived" => true)
    assert_includes output, "### Research deployment options (ID: #{sessions(:router_child_archived).id})"
  end

  # Parity with the dashboard's status multi-select: an agent must be able to ask the
  # same "any of these statuses" question a human can tick in the Filters section.
  test "status accepts an array and matches any of them" do
    running = sessions(:router_child_running)
    needs_input = sessions(:needs_input)

    output = @tool.call("status" => [ "running", "needs_input" ], "per_page" => 100)

    assert_includes output, "(ID: #{running.id})"
    assert_includes output, "(ID: #{needs_input.id})"
    assert_not_includes output, "(ID: #{sessions(:waiting).id})"
  end

  test "naming archived in the status filter is enough to see archived sessions" do
    archived = sessions(:router_child_archived)

    output = @tool.call("status" => "archived", "per_page" => 100)

    assert_includes output, "(ID: #{archived.id})"
  end

  test "an invalid status inside the array is rejected" do
    error = assert_raises(Mcp::ToolError) { @tool.call("status" => [ "running", "chartreuse" ]) }
    assert_match(/Invalid status: chartreuse/, error.message)
  end

  test "status filter and pagination footer" do
    output = @tool.call("status" => "running", "per_page" => 1)

    assert_includes output, "- **Status:** running"
    assert_includes output, "*More sessions available. Use page=2 to see the next page.*"
  end

  test "invalid status raises a tool error" do
    error = assert_raises(Mcp::ToolError) { @tool.call("status" => "bogus") }
    assert_match(/Invalid status/, error.message)
  end

  # --- transcript content search (#714 gap 2) ---

  test "search_contents finds a session by a phrase only its transcript carries" do
    target = create_transcript_session(title: "Nondescript title", said: "the kestrel manoeuvre worked")

    without = @tool.call("query" => "kestrel manoeuvre")
    assert_equal "No sessions found matching the specified criteria.", without,
      "title/metadata search must not see transcript text"

    output = @tool.call("query" => "kestrel manoeuvre", "search_contents" => true)

    assert_includes output, "## Agent Sessions (transcript search)"
    assert_includes output, "### Nondescript title (ID: #{target.id})"
    assert_includes output, "Scan complete"
  end

  test "a multi-word query matches the phrase, not each word on its own" do
    target = create_transcript_session(title: "Phrase", said: "the harbour pilot signed off")
    apart = create_transcript_session(title: "Words apart", said: "a pilot met us at the harbour")

    output = @tool.call("query" => "harbour pilot", "search_contents" => true)

    assert_includes output, "(ID: #{target.id})"
    assert_not_includes output, "(ID: #{apart.id})",
      "an agent uses this to confirm a session said something, so a two-word query that ORs its " \
      "words answers with a shortlist it still has to download and grep (#405)"
  end

  test "search_contents remains a superset of the title search" do
    output = @tool.call("query" => "Configure Hatchbox deployment", "search_contents" => true)

    assert_includes output, "### Configure Hatchbox deployment (ID: #{sessions(:router_child_running).id})"
  end

  test "a content search that stops early says so and hands back a cursor" do
    newer = create_transcript_session(title: "Newer", said: "shared phrase here", created_at: 1.hour.ago)
    older = create_transcript_session(title: "Older", said: "shared phrase here", created_at: 2.hours.ago)

    output = @tool.call("query" => "shared phrase here", "search_contents" => true, "per_page" => 1)

    assert_includes output, "(ID: #{newer.id})"
    assert_not_includes output, "(ID: #{older.id})"
    assert_includes output, "Scan incomplete"
    assert_match(/scan_cursor="[^"]+"/, output)

    cursor = output[/scan_cursor="([^"]+)"/, 1]
    resumed = @tool.call(
      "query" => "shared phrase here", "search_contents" => true, "per_page" => 25, "scan_cursor" => cursor
    )

    assert_includes resumed, "(ID: #{older.id})"
    assert_not_includes resumed, "(ID: #{newer.id})"
  end

  test "a content search with no matches says the scan was complete rather than just empty" do
    output = @tool.call("query" => "no session ever said this", "search_contents" => true)

    assert_includes output, "No sessions matched"
    assert_includes output, "Scan complete"
  end

  test "a transcript search over the limit is refused and says so, and the limit is given back" do
    args = { "query" => "anything", "search_contents" => true }
    slots = Mcp::Tools::QuickSearchSessions.const_get(:CONTENT_SEARCHES)
    slots.acquire(Mcp::Tools::QuickSearchSessions::MAX_CONCURRENT_CONTENT_SEARCHES)
    begin
      error = assert_raises(Mcp::ToolError) { @tool.call(args) }
      assert_includes error.message, "Nothing was searched"
      assert_includes @tool.call("query" => "anything"), "No sessions found"
    ensure
      slots.release(Mcp::Tools::QuickSearchSessions::MAX_CONCURRENT_CONTENT_SEARCHES)
    end

    3.times { assert_includes @tool.call(args), "Scan complete" }
  end

  test "search_contents is ignored without a query, and pagination still applies" do
    output = @tool.call("search_contents" => true, "status" => "running", "per_page" => 1)

    assert_includes output, "## Agent Sessions"
    assert_not_includes output, "(transcript search)"
  end

  test "an over-long query is rejected on the content path too" do
    error = assert_raises(Mcp::ToolError) do
      @tool.call("query" => "x" * 1001, "search_contents" => true)
    end
    assert_match(/Query too long/, error.message)
  end

  # #683: `query` reaches metadata and custom_metadata, which is where a router-spawned
  # session carries the issue it is working — so an agent that searches by the issue's
  # identifier gets an exact duplicate check. It does NOT reach the prompt column, and
  # the description must not suggest it does.
  test "query matches custom_metadata but not the prompt" do
    session = Session.create!(
      title: "Fix the login timeout", prompt: "Context first. Then: work https://github.com/test/repo/issues/9876",
      git_root: "https://github.com/test/repo.git", agent_runtime: "claude_code", status: :needs_input,
      custom_metadata: { "tracking_issue" => "https://github.com/test/repo/issues/4321" }
    )

    output = @tool.call("query" => "repo/issues/4321")
    assert_includes output, "(ID: #{session.id})"

    assert_equal "No sessions found matching the specified criteria.", @tool.call("query" => "repo/issues/9876")
  end

  test "the tool description no longer claims to search titles only" do
    description = Mcp::Tools::QuickSearchSessions.rendered_description

    assert_not_includes description, "This tool only searches session titles"
    assert_includes description, "search_contents"
    # #683: the description also has to stop implying `query` is title-only, since it
    # has always reached metadata and custom_metadata as well.
    assert_includes description, "custom_metadata"
    assert_includes description, "`query` never reads the prompt column"
  end

  # #683: the two facts an agent needs to deduplicate correctly, stated where the agent
  # reads them — in the tool's own schema, not in the source or the catalog prose.
  test "show_archived's description says the default hides finished work" do
    schema = Mcp::Tools::QuickSearchSessions.input_schema.to_h.deep_symbolize_keys

    show_archived = schema.dig(:properties, :show_archived, :description)
    assert_includes show_archived, "Default: false"
    assert_includes show_archived, "a session that finished a piece of work has archived itself"
    assert_includes show_archived, "sets this true"
    assert_includes show_archived, 'names "archived" in status, which includes them too'

    query = schema.dig(:properties, :query, :description)
    assert_includes query, "metadata/custom_metadata JSON"
    assert_includes query, "not against the prompt"
    assert_includes query, "several words are a PHRASE"

    description = Mcp::Tools::QuickSearchSessions.rendered_description
    assert_includes description, "show_archived: true"
  end

  test "the description says the prompt preview is a leading prefix of a fixed length" do
    description = Mcp::Tools::QuickSearchSessions.rendered_description
    length = Mcp::Tools::QuickSearchSessions::MAX_PROMPT_DISPLAY_LENGTH

    assert_includes description, "a leading prefix of the prompt"
    assert_includes description, "an identifier named later in the prompt is not shown"
    assert_includes description, "a preview of the first #{length} characters"
  end

  test "prompt preview is truncated to the documented leading prefix" do
    session = sessions(:running)
    length = Mcp::Tools::QuickSearchSessions::MAX_PROMPT_DISPLAY_LENGTH
    # An identifier past the prefix is exactly what the description warns is not shown.
    session.update!(prompt: "#{'x' * length}https://github.com/test/repo/issues/4321")

    output = @tool.call("id" => session.id, "verbose" => true)

    assert_includes output, "- **Prompt:** #{'x' * length}..."
    assert_not_includes output, "issues/4321"
  end

  # ==========================================================================
  # Payload size: the compact row, and what it says it left out (#652)
  # ==========================================================================

  # The contract the schema states. `per_page: 100` is advertised, so a full page
  # has to be returnable — with the full row it was 54,034 characters and the
  # runtime refused it outright.
  test "a full page of the advertised per_page fits well inside a tool result" do
    100.times do |i|
      Session.create!(
        title: "Wake spot sessions parked on an auth outage in precedence order (issue ##{600 + i})",
        prompt: "p" * 4_000, git_root: "https://github.com/tadasant/zimmer.git", branch: "main",
        agent_runtime: "claude_code", status: :waiting, scheduling_class: SessionGenesis::SPOT,
        precedence: 1_000 - i, mcp_servers: %w[playwright-custom context7 remote-fs-screenshots]
      )
    end

    compact = @tool.call("status" => "waiting", "agent_runtime" => "claude_code",
                         "priority_class" => "spot", "order" => "precedence", "per_page" => 100)
    verbose = @tool.call("status" => "waiting", "agent_runtime" => "claude_code",
                         "priority_class" => "spot", "order" => "precedence", "per_page" => 100,
                         "verbose" => true)

    assert_includes compact, "(issue #600)"
    assert_includes compact, "(issue #699)"
    assert compact.length < verbose.length / 1.8,
      "compact page should be well under half the verbose one (#{compact.length} vs #{verbose.length})"
  end

  test "the compact row keeps every scheduling field and drops the six it names" do
    session = sessions(:running)
    session.update!(prompt: "the whole brief", mcp_servers: [ "playwright-custom" ])

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Status:** running"
    assert_includes output, "- **Agent Runtime:** claude_code"
    assert_includes output, "- **Precedence:** #{session.precedence}"
    assert_includes output, "- **Created:**"
    assert_includes output, "- **Updated:**"
    assert_not_includes output, "- **Repository:**"
    assert_not_includes output, "- **Branch:**"
    assert_not_includes output, "- **Prompt:**"
    assert_not_includes output, "- **MCP Servers:**"
  end

  # A row that quietly dropped six fields would read exactly like a session that
  # has none of them set, so the omission is named in every response that has one.
  test "every compact response names what it omitted and how to get it back" do
    notice = "*Compact rows: the **Slug:**, **Repository:**, **Branch:**, **Prompt:**, " \
             "**MCP Servers:** lines are omitted"

    assert_includes @tool.call("id" => sessions(:running).id), notice
    assert_includes @tool.call("status" => "running"), notice
    assert_includes @tool.call("query" => "hello", "search_contents" => true), notice
  end

  test "verbose restores the full row and drops the notice" do
    session = sessions(:running)
    session.update!(prompt: "the whole brief", mcp_servers: [ "playwright-custom" ])

    output = @tool.call("id" => session.id, "verbose" => true)

    assert_includes output, "- **Repository:** #{session.git_root}"
    assert_includes output, "- **Branch:** #{session.branch}"
    assert_includes output, "- **Prompt:** the whole brief"
    assert_includes output, "- **MCP Servers:** playwright-custom"
    assert_not_includes output, "*Compact rows:"
  end

  # Compactness is about per-session detail, never about why a session is or is
  # not startable — those lines are the reason a fleet agent pages this listing.
  test "the paused and visibility lines survive a compact row" do
    session = sessions(:running)
    session.update!(status: :waiting, visibility: :hidden)

    output = @tool.call("id" => session.id)

    assert_includes output, "- **Visibility:**"
    assert_includes output, "presentation only"
  end

  test "agent_root narrows to the catalog root, as the dashboard's Advanced filter does" do
    root = AgentRootsConfig.all.first
    mine = Session.create!(git_root: "https://github.com/t/r.git", prompt: "p", title: "Rotate the deploy key here", status: :needs_input)
    mine.update_columns(metadata: mine.metadata.merge("agent_root_key" => root.name))
    other = Session.create!(git_root: "https://github.com/t/r.git", prompt: "p", title: "Rotate the deploy key there", status: :needs_input)
    other.update_columns(metadata: other.metadata.merge("agent_root_key" => "some-other-root"))

    output = @tool.call("query" => "Rotate the deploy key", "agent_root" => root.name)

    assert_includes output, "ID: #{mine.id}"
    refute_includes output, "ID: #{other.id}"
    assert_match(/No sessions found|found 0|0 sessions/i, @tool.call("query" => "Rotate the deploy key", "agent_root" => "no-such-root"))
  end

  # ---- CarPlay fit ----------------------------------------------------------

  test "carplay_fit is unfiltered by default, narrows when asked, and is reported on the row" do
    laptop = create_transcript_session(title: "needs the mac", said: "x")
    laptop.update!(carplay_fit: "laptop_only", carplay_fit_reason: "local_device", carplay_fit_source: "auto",
                   carplay_fit_line_count: laptop.transcript_line_count)
    ok = create_transcript_session(title: "say yes", said: "y")
    ok.update!(carplay_fit: "carplay_ok", carplay_fit_source: "human", carplay_fit_line_count: ok.transcript_line_count)
    untagged = create_transcript_session(title: "nobody judged", said: "z")

    everything = @tool.call({})
    assert_includes everything, "needs the mac"
    assert_includes everything, "- **CarPlay fit:** Laptop only (a local device) · auto · current — presentation only"
    assert_includes everything, "- **CarPlay fit:** CarPlay-ok · human · current"

    driving = @tool.call({ "carplay_fit" => "not_laptop_only" })
    assert_includes driving, "say yes (ID: #{ok.id})"
    assert_includes driving, "nobody judged (ID: #{untagged.id})"
    assert_not_includes driving, "needs the mac"

    assert_includes @tool.call({ "carplay_fit" => "laptop_only" }), "needs the mac"
    assert_not_includes @tool.call({ "carplay_fit" => "laptop_only" }), "say yes"
    assert_not_includes @tool.call({ "carplay_fit" => "untagged" }), "say yes"

    error = assert_raises(Mcp::ToolError) { @tool.call({ "carplay_fit" => "maybe" }) }
    assert_match(/Invalid carplay_fit/, error.message)
  end

  # --- match: "all_words" and the narrowing notes ---------------------------

  def create_titled_session(title, status: :needs_input, **attrs)
    Session.create!(title: title, prompt: "prompt", git_root: "https://github.com/test/repo.git",
                    agent_runtime: "claude_code", status: status, **attrs)
  end

  test "all_words finds a paraphrase the phrase search misses" do
    target = create_titled_session("Diagnose failed Zimmer quokka voice session")

    phrase = @tool.call("query" => "diagnose quokka")
    assert phrase.start_with?("No sessions found matching the specified criteria.")

    output = @tool.call("query" => "diagnose quokka", "match" => "all_words")
    assert_includes output, "(ID: #{target.id})"
  end

  test "all_words ANDs its words: a session missing one of them is not a match" do
    both = create_titled_session("Quokka harbour survey")
    one = create_titled_session("Quokka meadow survey")

    output = @tool.call("query" => "harbour quokka", "match" => "all_words")

    assert_includes output, "(ID: #{both.id})"
    assert_not_includes output, "(ID: #{one.id})", "words are AND-ed, never OR-ed (#405)"
  end

  test "all_words lets each word land in a different field" do
    target = create_titled_session("Quokka cleanup", custom_metadata: { "issue" => "tadasant/zimmer#98765" })

    output = @tool.call("query" => "cleanup 98765", "match" => "all_words")

    assert_includes output, "(ID: #{target.id})"
  end

  test "an unknown match is refused, on both paths" do
    assert_raises(Mcp::ToolError) { @tool.call("query" => "a", "match" => "fuzzy") }
    assert_raises(Mcp::ToolError) { @tool.call("query" => "a", "match" => "fuzzy", "search_contents" => true) }
  end

  # --- all_words with search_contents (#27935, failure mode 3) -----------------

  # Conversation 20's shape: the session's words are all there, but never side by side.
  # The title says "gateways", the transcript says "Obot" early and "gateway" much later.
  def create_obot_session(**attrs)
    Session.create!(
      title: "Research OSS MCP gateways", prompt: "prompt", git_root: "https://github.com/test/repo.git",
      agent_runtime: "claude_code", status: :archived,
      transcript: [
        { "type" => "user", "message" => { "role" => "user", "content" => "Start with Obot, then the others." } },
        { "type" => "assistant", "message" => { "role" => "assistant", "content" => "Read the docs for each one." } },
        { "type" => "assistant", "message" => { "role" => "assistant", "content" => "The gateway comparison is done." } }
      ],
      **attrs
    )
  end

  test "conversation 20: a phrase scan misses the session, all_words finds it, and the miss says why" do
    target = create_obot_session

    phrase = @tool.call("query" => "Obot gateway comparison", "search_contents" => true, "show_archived" => true)
    assert_not_includes phrase, "(ID: #{target.id})"
    assert_includes phrase, "as one exact phrase"
    assert_includes phrase, '"Obot gateway comparison" was matched as one exact phrase'
    assert_includes phrase, 'retry with match: "all_words"'
    assert_includes phrase, "Scan complete"

    loose = @tool.call("query" => "Obot gateway comparison", "search_contents" => true, "show_archived" => true,
                       "match" => "all_words")
    assert_includes loose, "(ID: #{target.id})"
    assert_includes loose, "with all of its words, in any order"
  end

  test "all_words with search_contents drops a session missing any one word" do
    target = create_obot_session

    output = @tool.call("query" => "Obot gateway kubernetes", "search_contents" => true, "show_archived" => true,
                        "match" => "all_words")

    assert_not_includes output, "(ID: #{target.id})"
    assert_includes output, "with all of its words, in any order"
    assert_not_includes output, "was matched as one exact phrase",
      "the phrase hint belongs to phrase mode only"
  end

  test "an empty transcript search says what the archived default hid, by title or metadata" do
    create_obot_session

    output = @tool.call("query" => "OSS MCP gateways", "search_contents" => true)

    assert_includes output, "No sessions matched"
    assert_includes output, "1 more archived session(s) match by title or metadata and are not shown"
  end

  test "an empty transcript search says what carplay_fit hid" do
    create_obot_session(status: :needs_input, carplay_fit: "laptop_only", carplay_fit_source: "auto",
                        carplay_fit_line_count: 5, carplay_fit_set_at: Time.current)

    output = @tool.call("query" => "OSS MCP gateways", "search_contents" => true, "carplay_fit" => "carplay_ok")

    assert_includes output, "1 more session(s) match by title or metadata but were left out by carplay_fit: carplay_ok"
  end

  test "an empty scan that stopped early does not call a live title match outside its window archived" do
    create_titled_session("Quokka outside the window", status: :needs_input)
    SessionContentSearch.stubs(:budget_seconds).returns(0)

    output = @tool.call("query" => "Quokka outside", "search_contents" => true)

    assert_includes output, "Scan incomplete"
    assert_not_includes output, "archived session(s) match",
      "the session is not archived; it is outside the window the scan reached"
  end

  test "a repeated word is still a phrase, and one word is a substring in either mode" do
    phrase = @tool.call("query" => "quokka QUOKKA", "search_contents" => true)
    assert_includes phrase, "as one exact phrase"
    assert_includes phrase, "was matched as one exact phrase"

    single = @tool.call("query" => "quokka", "search_contents" => true, "match" => "all_words")
    assert_includes single, "as a substring"
  end

  test "an incomplete scan that found nothing says the rest were not searched, not that they matter" do
    create_transcript_session(title: "Newer", said: "nothing here", created_at: 1.hour.ago)
    create_transcript_session(title: "Older", said: "nothing here either", created_at: 2.hours.ago)
    SessionContentSearch.stubs(:chunk_size).returns(1)
    SessionContentSearch.stubs(:budget_seconds).returns(0)

    output = @tool.call("query" => "quokka harbour", "search_contents" => true)

    assert_not_includes output, "have NOT been ruled out"
    assert_includes output, "were not searched"
    assert_includes output, "was matched as one exact phrase"
  end

  test "a multi-word phrase that finds nothing says how many sessions hold every word" do
    create_titled_session("Diagnose failed Zimmer quokka voice session", status: :archived)

    output = @tool.call("query" => "diagnose quokka")

    assert_includes output, "no session has this exact phrase, but 1 session(s) contain every one of its words (counting archived"
    assert_includes output, 'match: "all_words"'
  end

  test "a carplay_fit filter that hid a match says so" do
    laptop = create_titled_session("Quokka laptop-only lookup", carplay_fit: "laptop_only", carplay_fit_source: "auto",
                                   carplay_fit_line_count: 5, carplay_fit_set_at: Time.current)

    output = @tool.call("query" => "Quokka laptop-only", "carplay_fit" => "not_laptop_only")

    assert output.start_with?("No sessions found matching the specified criteria.")
    assert_includes output, "1 more session(s) match but were left out by carplay_fit: not_laptop_only"

    unfiltered = @tool.call("query" => "Quokka laptop-only")
    assert_includes unfiltered, "(ID: #{laptop.id})"
    assert_not_includes unfiltered, "**Note:**"
  end

  test "notes ride along with results, not only with an empty answer" do
    create_titled_session("Quokka notes visible")
    create_titled_session("Quokka notes archived", status: :archived)

    output = @tool.call("query" => "Quokka notes")

    assert_includes output, "Found 1 session(s)"
    assert_includes output, "1 more archived session(s) match and are not shown"
  end

  # Each of these queries can scan the whole sessions table, so how many run IS the latency.
  test "a search runs one search query, found or not" do
    create_titled_session("Wombat single scan")

    found = capture_searches { assert_includes @tool.call("query" => "Wombat single", "show_archived" => true), "Found 1 session(s) (page 1 of 1)" }
    missed = capture_searches { assert_includes @tool.call("query" => "wombatless", "show_archived" => true), "No sessions found" }

    assert_equal 1, found
    assert_equal 1, missed
  end

  test "a full page, and a page past the end, still report the true total" do
    3.times { |i| create_titled_session("Numbat paging #{i}") }
    args = { "query" => "Numbat paging", "per_page" => 2 }

    assert_includes @tool.call(args), "Found 3 session(s) (page 1 of 2)"
    assert_includes @tool.call(args.merge("page" => 2)), "Found 3 session(s) (page 2 of 2)"
    assert_includes @tool.call(args.merge("page" => 9)), "No sessions found"
  end

  test "pages come back in the listing's own order" do
    newest, middle, oldest = 3.times.map { |i| create_titled_session("Bilby order #{i}", created_at: i.hours.ago) }

    first = @tool.call("query" => "Bilby order", "per_page" => 2)
    second = @tool.call("query" => "Bilby order", "per_page" => 2, "page" => 2)

    assert_equal [ newest.id, middle.id ], first.scan(/\(ID: (\d+)\)/).flatten.map(&:to_i)
    assert_equal [ oldest.id ], second.scan(/\(ID: (\d+)\)/).flatten.map(&:to_i)
  end

  test "only a query with a trigram to look up is steered onto the indexes" do
    settings = -> { %w[enable_seqscan random_page_cost].map { |name| ActiveRecord::Base.connection.select_value("SHOW #{name}") } }
    original = settings.call

    # SET LOCAL lasts until the outermost transaction ends, which here is the test's own.
    assert_equal original, SessionSearchable.through_indexes("a-b") { settings.call }
    assert_equal [ "off", "1.1" ], SessionSearchable.through_indexes("abc") { settings.call }
  end

  def capture_searches(&block)
    count = 0
    counter = ->(*, payload) { count += 1 if payload[:sql].include?("ILIKE") }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record", &block)
    count
  end
end
