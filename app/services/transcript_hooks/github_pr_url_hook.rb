# Hook that records the GitHub Pull Requests **this session opened**, storing them
# in the session's custom_metadata as github_pull_request_urls (an array).
#
# That list is provenance, not a bookmark folder: the comment poller, the
# merge-conflict poller and the session header all key off it, and anything on it
# will have GitHub activity routed back to this session. So the question the hook
# answers is not "did a PR URL appear in this transcript" — it is **"does this
# transcript show this session opening that PR"**. Reading about a PR is not
# opening one.
#
# Four kinds of evidence count, and nothing else does:
#
#   1. CREATED — the URL appears in the output of a *successful* create: either
#      `gh pr create`, or a POST to a repo's REST `/pulls` collection
#      (`gh api repos/OWNER/REPO/pulls -X POST`), which is what an agent falls
#      back to when the GraphQL API behind `gh pr create` is down. The strongest
#      signal there is, so it holds for any repo: an agent running on
#      `owner/repo` that opens a PR against `other-org/other-repo` is tracked,
#      bounded only by the repo the command itself names — which a REST create
#      always does, in the endpoint path.
#   2. MCP-CREATED — the URL appears in the result of a successful
#      `mcp__<server>__create_pull_request` tool call, which is how a session
#      holding a GitHub MCP server opens a PR: a structured tool call, not a
#      shell command, so no amount of command parsing can see it. Held to the
#      same-repo guard on both ends — the repo the call's own input names and the
#      repo the URL belongs to — for the reason under #create_repo_from_mcp_input.
#   3. RE-CREATED — the URL appears in a *failed* create next to an "already
#      exists" message, i.e. the PR for the branch we just tried to push.
#      Weaker (the failure text is not ours), so it is held to the same-repo guard.
#
#      Whether a create *failed* is itself read per command, not per tool call. A
#      result carries one error flag for a whole shell script, and in a shell that
#      flag is the status of whatever ran last — so a `gh pr create ... | tail -1;
#      gh pr view ...` reports the `gh pr view`, and a successful create in front
#      of it is not a failed one. See #create_exit_status_observed? (#620).
#   4. CLAIMED — the agent's own prose says it opened the PR ("Opened PR: <url>").
#      This is what catches creation paths none of the above see — a wrapper
#      script, an MCP tool whose name is not the one above, the web UI. Weakest of
#      the four, so it too is held to the same-repo guard and to a creation phrase
#      adjacent to the URL.
#
# What is deliberately NOT evidence:
#
#   - A same-repo URL sitting in an unrelated tool result. Matching on the repo
#     alone hands a session that merely ran `gh pr view` (a merge gate, a
#     reviewer, anything reading the repo's PR list) someone else's PR as its
#     own — and with it that PR's comments and merge-conflict notifications
#     (#214).
#   - The output of a `gh api repos/OWNER/REPO/pulls` that does not POST. Same
#     endpoint as the REST create above, opposite meaning: a GET is a *list* of
#     the repo's open PRs, which is the #214 shape again. Nor does a POST
#     somewhere else on the line make one: creates are read per command segment,
#     never across the whole script.
#   - Anything much out of a create whose success was only *inferred* — a line
#     that exited non-zero somewhere after the create. One URL only, on this
#     session's own repo unless the create named another, and nothing at all when
#     a PR listing shared the line. See #urls_from_successful_create.
#   - The result of an MCP tool that writes *about* a pull request rather than
#     opening one. `create_pull_request_review` and
#     `create_pull_request_review_comment` sit next to `create_pull_request` in
#     github-mcp-server's tool list, so the tool half of the name is matched
#     whole — the same rule the REST endpoint's `/pulls` gets, for the same
#     reason.
#   - The output of a command that merely *mentions* a create. `gh pr create`
#     inside a quoted argument to `grep`, `rg`, `sed` or `echo` is data, not an
#     invocation, and a command that searches this very file for the literal has
#     the header you are reading — example URL included — as its result (#772).
#     A create is read out of what a command runs, never out of what it quotes.
#   - A URL in a user message. Zimmer's own trigger prompts carry PR URLs
#     ("comment on your PR <url>"), so adopting them would let one misrouted
#     notification bootstrap a permanent wrong association.
#   - Anything in the part of a fork's transcript it did not write. A fork starts
#     life holding a copy of the source session's conversation, so the source's
#     own `gh pr create` sits in it as CREATED evidence. Only the messages after
#     the fork point are read; see `#own_parsed_transcript`.
#   - Anything at all in a status-summary fork's transcript, including the one
#     turn it writes itself. Such a fork exists to answer a question about
#     another session and opens nothing, ever. Guarded outright at the top of
#     `#call`, above and beyond the fork-point trim.
#
# Every rule above is a bet against the opposite failure — a session that opened a
# PR and has nothing recorded, which silently switches off every GitHub
# integration for it (#89). Two backstops stand behind them, because reading a
# transcript can only find a URL that was printed into it:
#
#   - A create that ran, was not seen to fail, and printed no URL — `gh pr create
#     ... 2>&1 | tail -2` since `gh` 2.106.0 appends a hint after the URL — is
#     recorded under `github_pr_unresolved_creates` with the branch it names,
#     and Github::SessionPrReconciler asks GitHub for the PR on that branch.
#   - `.warn_if_pr_goal_captured_no_url`: when a session with a PR-flavored goal
#     comes to rest — finishing a turn, failing, or being archived — with an
#     empty list, it runs the same reconciler against the clone's branch, and
#     says so once in the session timeline instead of failing quietly.
#
# Runtime support: both Claude Code and OpenAI Codex sessions are handled. The two
# runtimes write very different transcript shapes, so locating the creating
# invocations, their results, whether a result failed, and the agent's own prose is
# dispatched on the session's agent_runtime. That shape handling lives in
# TranscriptHooks::ToolCallParser, which this hook shares with
# GithubCommentAuthorshipHook. The MCP-CREATED tier reaches those two runtimes
# only: Pi calls every MCP server through one proxy tool rather than by name, so
# there is no `mcp__<server>__create_pull_request` in a Pi transcript to key on
# (see TranscriptHooks::PiToolCallParser#structured_tool_calls).
#
# This hook is registered by default via the transcript hooks initializer.
#
class TranscriptHooks::GithubPrUrlHook < TranscriptHooks::BaseHook
  # A tool call's command is a whole shell script, and a create has to be read out
  # of the one command that ran it rather than the line it shares.
  include TranscriptHooks::ShellSegments

  # Regex pattern to match GitHub PR URLs
  # Captures URLs like: https://github.com/owner/repo/pull/123
  # Uses explicit character classes to prevent subdomain spoofing attacks
  # (e.g., github.com.evil.com would NOT match)
  GITHUB_PR_URL_PATTERN = %r{https://github\.com/[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+/pull/\d+}

  # `gh pr create` as a command being run — which is not the same thing as the
  # literal appearing in one. It is matched against the segment's #unquoted view
  # (TranscriptHooks::ShellSegments), so the same three words handed to another
  # command as *data* count for nothing: session 11898 ran
  # `grep -n "def \|pull/\|gh pr create\|..." github_pr_url_hook.rb` over this very
  # file, and its result — the header you are reading, example URL included — was
  # read as a PR that session had opened (#772). `rg 'gh pr create'`, an `echo`,
  # and a `sed` script are the same shape.
  #
  # Matched anywhere in what survives that, deliberately, rather than at the front
  # of the segment. A create sits behind all sorts of things in command position —
  # `cd ... &&`, `GH_TOKEN=x`, `timeout 120`, `until ...; do`, `sudo -E`, `xargs`,
  # Codex's `bash -lc` wrapper — and an anchor drops every one it does not
  # enumerate. Missing a real create is the worse failure of the two: it switches
  # every GitHub integration off for that session, in silence (#89).
  #
  # Still a heuristic, not a shell parser. Two shapes read as an invocation and are
  # not one: an unquoted mention (`echo gh pr create`, a `#` comment), and a line
  # of a heredoc body, which is quoted by the heredoc rather than by anything this
  # can see.
  GH_PR_CREATE_PATTERN = /\bgh\s+pr\s+create\b/

  # `gh pr create` goes through GitHub's GraphQL API, and when that API is down
  # the REST API usually is not — so the fallback an agent reaches for is
  # `gh api repos/OWNER/REPO/pulls -X POST`. A GitHub outage on 2026-08-17
  # produced exactly that, wrapped in a retry loop, and the PR it opened was
  # recorded nowhere: #89's failure arriving through a creation path this hook
  # did not know about.
  #
  # A REST create is recognised from three things holding in ONE command segment
  # (TranscriptHooks::ShellSegments): the segment runs `gh api`, it addresses a
  # repo's `/pulls` collection, and it POSTs. Segment, not shell line, because
  # `gh api repos/o/r/pulls --jq '.[]' && gh api repos/o/r/issues/1/comments -X POST`
  # is a *list* next to an unrelated write, and reading the two together adopts
  # every PR the list printed — #214 through a new door.
  GH_API_PATTERN = /\Agh\s+api\b/

  # An explicit method flag, whatever it names: `-X POST`, `-XPOST`,
  # `--method POST`, `--method=POST` — and equally `-X GET`, which is what makes
  # this a capture rather than a POST test. An explicit method is authoritative,
  # so `gh api repos/o/r/pulls -X GET -f state=open` stays a list.
  HTTP_METHOD_FLAG_PATTERN = /(?<![\w-])(?:-X|--method)[=\s]*["']?([A-Za-z]+)/

  # `gh api` sends GET until a parameter is supplied and POST from then on, so a
  # bare field flag is as much a create as an explicit method — and it is the
  # shorter spelling an agent is likely to reach for. (The sibling hook,
  # GithubCommentAuthorshipHook, reads `gh api` writes the same way.)
  GH_API_FIELD_FLAG_PATTERN = /(?<![\w-])(?:-f|-F|--field|--raw-field|--input)[=\s]/

  # The `repos/<slug>/pulls` collection, and nothing nested under it: a POST to
  # `.../pulls/7/reviews` or `.../pulls/7/comments` writes *about* a pull request
  # rather than opening one. The endpoint may be bare or a full
  # `https://api.github.com/...` URL; both carry this path.
  GH_API_PULLS_ENDPOINT_PATTERN = %r{\brepos/([^\s"';|&]+)/pulls(?![\w/])}

  # A slug that names its repo outright. An endpoint can also carry `gh`'s own
  # `{owner}/{repo}` placeholders or a shell variable the script expanded
  # (`repos/$SLUG/pulls`) — both of which resolve, in practice, to the clone the
  # command runs in, and neither of which can be read out of the text.
  STATIC_OWNER_REPO_PATTERN = %r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z}

  # Cheap precheck before a command is segmented: most shell calls in a transcript
  # are neither kind of create, and segmenting every one of them (commands include
  # whole heredoc bodies) to find that out is wasted work.
  GH_CREATE_INVOCATION_PATTERN = /\bgh\s+(?:pr\s+create|api)\b/

  # The `--repo owner/name` (or `-R owner/name`) a `gh` command targets.
  REPO_FLAG_PATTERN = /(?:--repo|-R)[=\s]+["']?([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)/

  # An MCP tool that opens a pull request. Both runtimes name an MCP tool
  # `mcp__<server>__<tool>` — Claude Code joins the two halves with `__`, and
  # codex-rs does the same through `MCP_TOOL_NAME_DELIMITER` (see
  # CodexMcpStatusDetector) — so one pattern reads both shapes.
  #
  # The name must END on the tool `create_pull_request`, which is the same rule
  # the REST endpoint gets (`/pulls` and nothing nested under it) for the same
  # reason: github-mcp-server also exposes `create_pull_request_review` and
  # `create_pull_request_review_comment`, which write *about* a pull request
  # rather than opening one, and a prefix match would read both as creates.
  #
  # The `mcp__` prefix is required rather than matching a bare
  # `create_pull_request`. An MCP tool name is namespaced by a server Zimmer
  # configured for the session; an unprefixed tool name belongs to whatever a
  # runtime, a plugin or a subagent happens to expose, which is not a namespace
  # this can reason about.
  MCP_PR_CREATE_TOOL_PATTERN = /\Amcp__.+__create_pull_request\z/

  # The `owner/repo` an MCP create names in its own input. github-mcp-server takes
  # the two halves as separate fields; a server that takes one slug spells it
  # `repo` or `repository`. Anything else names no repo that can be read.
  MCP_INPUT_OWNER_KEY = "owner"
  MCP_INPUT_REPO_KEYS = %w[repo repository].freeze

  # `gh pr list` as a command being run. Read against the segment's #unquoted view
  # for the same reason a create is: the three words in a `grep` pattern are data.
  #
  # A listing is the #214 shape in its purest form — every open PR on the repo,
  # printed into the same blob as a create — and #urls_from_successful_create
  # declines outright when one shares a line with a create whose success it had to
  # infer. See there.
  GH_PR_LIST_PATTERN = /\bgh\s+pr\s+list\b/

  # `gh pr create` exits non-zero when the branch already has a PR, printing
  # "a pull request for branch \"x\" into branch \"main\" already exists: <url>".
  # That URL is the PR for the branch this session just pushed, so it is ours —
  # unlike the other ways a create can fail (auth, protected branch), which do
  # not name a PR at all.
  PR_ALREADY_EXISTS_PATTERN = /already exists/i

  # The head branch a create names: `--head x` / `-H x` on `gh pr create`, and the
  # `head=x` field of a REST create.
  CREATE_HEAD_FLAG_PATTERN = /(?<![\w-])(?:--head|-H)[=\s]+["']?([^\s"';|&]+)/
  REST_HEAD_FIELD_PATTERN = /(?<![\w-])(?:-f|-F|--field|--raw-field)[=\s]+["']?head=([^\s"';|&]+)/

  # A creation claim in the agent's own prose. Two shapes are accepted, both
  # requiring the claim to sit immediately before the URL with no sentence break
  # in between:
  #   - a completed creation verb running straight into the URL ("I've opened <url>")
  #   - a creation verb, a PR noun, then the URL ("Created the draft PR at <url>")
  #
  # Only inflected verbs count, never the bare stem. "Open" is an adjective as
  # often as it is a verb, and "the open PR: <url>" or "two open PRs: <url>" is
  # exactly how prose refers to *someone else's* PR — the reading this hook exists
  # to reject. For the same reason the adjacent-to-URL shape takes past tense only:
  # "Opening <url>" is what an agent says about a page it is about to read.
  #
  # The PR noun is what keeps "creating a plan to review <url>" out: an agent
  # narrating work *about* a PR does not use that shape.
  #
  # All three are case-insensitive in their own right: an interpolated Regexp
  # keeps its own flags, so an outer /i would not reach them ("Opened" would never
  # match a lowercase-only verb list).
  COMPLETED_CREATION_VERB = /(?:opened|created|submitted|raised|filed)/i
  CREATION_VERB = /(?:open(?:ed|ing)|creat(?:ed|ing)|submit(?:ted|ting)|rais(?:ed|ing)|fil(?:ed|ing))/i
  PR_NOUN = /(?:PRs?|pull\s+requests?)/i
  CREATION_CLAIM_PATTERN = /
    (?:
      \b#{COMPLETED_CREATION_VERB}\b[\s:\-—>*_`"']*             # verb runs into the URL
      |
      \b#{CREATION_VERB}\b[^.!?\n]{0,30}\b#{PR_NOUN}\b[^.!?]{0,25}   # verb ... PR ... URL
    )
    \z
  /x

  # How much text before a URL is examined for a creation claim (or an
  # "already exists" message). Long enough for a normal sentence, short enough
  # that an unrelated earlier sentence cannot vouch for the URL.
  CLAIM_WINDOW = 160

  # A goal that asks for a pull request to be *opened*. Goals are free text (the
  # goal catalog's description is copied onto the session), so this is a phrase
  # match, not an id lookup — and it has to be a phrase match rather than a bare
  # "does the goal say PR", because the catalog's read-only goal says "do not
  # create files, PRs, or branches", which mentions PRs precisely to forbid them.
  PR_GOAL_PATTERNS = [
    /\bopen-pr\b/i,                                                            # the skill that opens one
    /\b#{PR_NOUN}\b[^.\n]{0,25}\bis\s+open/i,                                  # "the PR is open"
    # "open a reviewed, green PR". Not the "file" stem: "files, PRs" is a noun.
    /\b(?:open|creat|submit|rais)\w*[,\s]+
     (?:(?:a|an|the|your|one|another|new|draft|reviewed|green|unmerged)[,\s]+)*
     #{PR_NOUN}\b/xi
  ].freeze

  # The warning a PR-flavored goal gets when nothing was recorded. Its opening
  # clause doubles as the marker that keeps a session pausing ten times from
  # warning ten times — deduplicating on the log itself rather than on a
  # custom_metadata flag keeps this path out of the way of the hook's own
  # concurrent writes to that column.
  MISSING_PR_URL_WARNING = "[GitHub] This session's goal asks for a pull request, and no PR URL has been captured " \
                           "for it yet. Zimmer records only a PR it can see the session open (the result of a " \
                           "`gh pr create`, a REST create or an MCP `create_pull_request`, or the agent saying " \
                           "it opened one), so GitHub comment and merge-conflict notifications are not running here. " \
                           "Zimmer is also asking GitHub for a PR opened from this session's branch, and links it " \
                           "if it finds one."
  MISSING_PR_URL_WARNING_MARKER = "[GitHub] This session's goal asks for a pull request"

  # Warn — once, in the session's own timeline — when a session whose goal is
  # about opening a pull request reaches a rest state with no PR recorded. The
  # whole GitHub integration hangs off github_pull_request_urls, and its failure
  # mode is silence, so this is the one place that says the quiet part out loud.
  #
  # Called from the session state machine's three rest states: `pause` (turn
  # completion), `fail` and `archive` — the transitions after which nothing runs
  # unless a person comes back to the session. `pause` is every hand-back to the
  # user, not only the last one, so it catches the miss while the same session
  # can still act on it. `fail` and `archive` catch the ones `pause` never sees:
  # a session that dies mid-turn, or is trashed straight from `needs_input`,
  # would otherwise be recorded nowhere at all (#313).
  #
  # Not every `pause` is a hand-back, and the ones that are not do not call this.
  # A recovery pause is Zimmer restarting its own interrupted process — a deploy,
  # a re-picked job row — and the session is resumed from it within seconds by a
  # sweep that promised to. The state machine defers the call there on the same
  # test it defers the pause's wake and push on
  # (SessionStateMachine#announcement_deferred_to_recovery_sweep?), and
  # SessionContinuation makes it when that promise expires.
  #
  # `failed` and `archived` are not literally terminal — `resume` runs from
  # `failed` and `unarchive_to_*` from `archived` — so this shares `pause`'s
  # point-in-time honesty: the warning states what was true when it was written
  # ("no PR URL yet") and is never retracted if the session is revived and does
  # open one.
  #
  # Reaching those two states from `waiting` is the one shape that is not a miss.
  # `fail` and `archive` both transition directly from it, so a session created
  # and trashed before it started — or swept up by
  # `HealthMonitorService#archive_old_sessions`, which bulk-archives every
  # non-archived session untouched for seven days — would otherwise be told its
  # PR-flavored goal produced no PR when it never ran a turn to produce one
  # with. True and useless, in exactly the place the warning is meant to be a
  # signal. `Session#before_first_agent_turn?` is the carve-out (#356).
  #
  # Repeats are the dedup guard's job; *which* rest state spends the budget is
  # the call site's. The guard below looks for an existing
  # MISSING_PR_URL_WARNING_MARKER log on the session, so every call site shares
  # one budget of one warning per session: a session that pauses, warns, and
  # later archives says it once. Adding a call site therefore costs nothing in
  # timeline spam — but a call site that fires at a moment the session is not
  # actually at rest costs the whole budget, and the warning it writes is stale
  # by the time it is true. That is #558, and it is why the call sites are the
  # rest states rather than the transitions: one budget only buys one shot.
  #
  # Never raises: a warning that breaks a state transition would be worse than
  # the thing it warns about — and on `fail` and `archive` it would break a
  # transition that is running cleanup.
  #
  # @param session [Session]
  # @return [void]
  def self.warn_if_pr_goal_captured_no_url(session)
    # A status-summary fork is Zimmer's own throwaway and never opens anything.
    # It cannot be left to the goal check below: SessionStatusSummaryGenerator
    # strips the inherited goal in `prepare_fork`, but `abandon_fork` archives a
    # fork made before that point — which still carries the source's "open a PR"
    # and an empty URL list — so the goal is only usually nil by then.
    return if session.status_summary_fork?
    return if session.goal.blank?
    return unless PR_GOAL_PATTERNS.any? { |pattern| pattern.match?(session.goal) }

    return if session.custom_metadata&.dig("github_pull_request_urls").present?
    # A session that never got an agent turn had no chance to open anything, so
    # there is no miss to report — see the `waiting` paragraph above (#356).
    #
    # `before_first_agent_turn?` rather than "is the transcript empty", for two
    # reasons. It reads `metadata["runtime_started"]` first, so a session that
    # ran short-circuits before `transcript` is touched at all — no query, no
    # large-column read, on either branch. And it is the conservative half of
    # the pair: `runtime_started` merely being *present* means a runtime was
    # spawned here once, and the warning still fires. Suppressing more than
    # never-ran sessions would re-open #313, whose failure is a diagnostic that
    # stays silent.
    #
    # That conservatism has a cost, and it is deliberate rather than overlooked.
    # `runtime_started` is written `false` — not removed — by the paths that
    # keep a session's history: `ProcessLifecycleManager#fresh_start!`,
    # `Sessions::RestartUnstartedTurn`, `ForkSessionService`, and
    # `AgentSessionJob#clear_runtime_started_if_nothing_persisted`. That last
    # one is Zimmer's own finding that a killed process wrote no conversation,
    # so a spawn that died AFTER its pid was recorded is still warned about
    # here. Left that way on the #313 asymmetry: a warning too many is read and
    # dismissed, a warning too few is never read at all.
    #
    # The paths that *remove* the key outright — `SETUP_ARTIFACT_KEYS` and
    # `PRE_PROMPT_RESTART_KEYS`, i.e. restarting the whole setup pipeline — are
    # each gated on a session with no conversation to lose, which is what keeps
    # this guard honest across them. A restart reason that could fire mid-
    # conversation would break that, and would take the backstop's voice with it.
    #
    # Assumes a fully loaded row: the blanket rescue below would turn an
    # `ActiveModel::MissingAttributeError` from a `transcript`-less `select`
    # into a silently skipped warning rather than a crash. No call path does
    # that today.
    return if session.before_first_agent_turn?

    # Before saying so, ask GitHub. A PR whose URL never reached the transcript —
    # a wrapper script, a subagent, a create piped through `tail` — is still a PR
    # on a branch this session pushed, and Github::SessionPrReconciler links it
    # when it finds one. Every rest, not once: the PR may be opened after the
    # first one, and a session on its base branch costs the pass a `git
    # symbolic-ref` and no GitHub call.
    enqueue_pr_reconcile(session)

    return if session.logs.where(level: "warning").where("content LIKE ?", "#{MISSING_PR_URL_WARNING_MARKER}%").exists?

    Rails.logger.warn(
      "[GithubPrUrlHook] Session #{session.id} came to rest with a pull-request goal but no PR URL " \
      "captured; GitHub comment and merge-conflict polling will not run for it"
    )
    session.logs.create!(level: "warning", content: MISSING_PR_URL_WARNING)
  rescue => e
    Rails.logger.error "[GithubPrUrlHook] Failed to warn about missing PR URL for session #{session.id}: #{e.message}"
  end

  def self.enqueue_pr_reconcile(session)
    GithubSessionPrReconcileJob.perform_later(session.id)
  rescue => e
    Rails.logger.error "[GithubPrUrlHook] Failed to enqueue a PR reconcile for session #{session.id}: #{e.message}"
  end

  def call
    # A status-summary fork opens nothing, and it is the one session whose
    # transcript is not its own: SessionStatusSummaryGenerator forks the source
    # session, so every `gh pr create` the source ever ran is sitting in the
    # fork's copied transcript. Every rule below then reads as CREATED evidence
    # and credits the fork with the source's pull requests.
    #
    # That is not a cosmetic misattribution. `Session.with_github_prs` is keyed
    # on this list for any session that is not archived or failed, so the
    # credited fork joins the PR, comment and
    # merge-conflict pollers — and the PR poller answers an open -> merged
    # transition by queueing "your PR merged, you may archive" onto it. The fork
    # is Zimmer's own throwaway: nobody reads it, and the harvest job archives it
    # as soon as the blurb is out, which retires that message `undelivered` and
    # pages. Production session 6335 was credited with all seven of session 684's
    # pull requests 16 seconds after it was forked, and stranded the merge
    # notification for one of them ~10 minutes later.
    #
    # `warn_if_pr_goal_captured_no_url` already declines to reason about a fork's
    # empty list for the same reason; this is the writing half of that guard.
    #
    # Kept as its own outright guard even though #own_parsed_transcript now drops
    # every fork's copied prefix. That trim would already have prevented the
    # production page — a summary fork is forked at the source's *last* message,
    # so the whole of the source's conversation, creates included, is prefix —
    # but it is not the same statement. This one says the stronger thing: a
    # session Zimmer created to write a blurb opens nothing, ever, so not even
    # its own turn counts. And it holds without depending on the fork point
    # having been recorded.
    return if session.status_summary_fork?

    new_pr_urls = extract_pr_urls
    hand_unresolved_creates_to_reconciler
    return if new_pr_urls.empty?

    # Read and write under the row lock Github::SessionPrReconciler appends under,
    # so a URL it links between this read and this write is not overwritten. The
    # reload first is what this always did before reading the list, and it is
    # also what `with_lock` demands of a row with unsaved in-memory changes.
    session.reload
    session.with_lock { record_urls(new_pr_urls) }
  end

  private

  def record_urls(new_pr_urls)
    existing_urls = session.custom_metadata&.dig("github_pull_request_urls") || []
    # Add new URLs to the end (most recent last), avoiding duplicates
    updated_urls = existing_urls + (new_pr_urls - existing_urls)

    return if updated_urls == existing_urls

    # Track when each PR URL was first associated with this session
    # This timestamp is used to filter out historical comments that existed
    # before the session started tracking the PR
    existing_timestamps = session.custom_metadata&.dig("github_pr_tracking_started_at") || {}
    updated_timestamps = existing_timestamps.dup
    current_time = Time.current.iso8601

    (new_pr_urls - existing_urls).each do |pr_url|
      # Only set timestamp for truly new PR URLs (not already tracked)
      updated_timestamps[pr_url] ||= current_time
    end

    updates = { "github_pull_request_urls" => updated_urls }
    updates["github_pr_tracking_started_at"] = updated_timestamps if updated_timestamps != existing_timestamps

    update_custom_metadata(updates)
    Rails.logger.info "[GithubPrUrlHook] Found #{new_pr_urls.size} new PR URL(s) for session #{session.id}: #{new_pr_urls.join(', ')}"
  end

  # Record each create that printed no PR URL — once, by tool-call id, with the
  # branch it names — and ask Github::SessionPrReconciler to find its PR on
  # GitHub. The record is what keeps a transcript rescanned on every broadcast
  # from enqueuing the same lookup every time; the branch is what the lookup
  # asks about.
  #
  # Never raises: the lookup is a backstop, and the hook's own recording above
  # matters more than it.
  def hand_unresolved_creates_to_reconciler
    return if unresolved_creates.empty?

    # Checked against the row already in memory first: once a session has an
    # unresolved create, every rescan finds it again, and a reload of the whole
    # row per broadcast to learn "already handed over" would be wasted.
    key = Github::SessionPrReconciler::UNRESOLVED_CREATES_KEY
    return if unresolved_creates.keys.all? { |id| session.custom_metadata&.dig(key)&.key?(id) }

    known = get_custom_metadata(key) || {}
    fresh = unresolved_creates.reject { |id, _| known.key?(id) }
    return if fresh.empty?

    now = Time.current.iso8601
    additions = fresh.to_h { |id, command| [ id, { "head" => create_head_branch(command), "at" => now } ] }
    update_custom_metadata(Github::SessionPrReconciler::UNRESOLVED_CREATES_KEY => known.merge(additions))
    GithubSessionPrReconcileJob.perform_later(session.id)
    Rails.logger.info "[GithubPrUrlHook] Session #{session.id}: #{fresh.size} PR create(s) printed no PR URL; asking GitHub by branch"
  rescue => e
    Rails.logger.error "[GithubPrUrlHook] Failed to hand unresolved creates to the reconciler for session #{session.id}: #{e.message}"
  end

  # The head branch a create names, or nil when it names none — a `gh pr create`
  # with no `--head` opens the PR from the branch the clone has checked out, which
  # the reconciler reads for itself. An `owner:branch` head is reduced to the
  # branch, which is what GitHub's `--head` filter matches.
  #
  # Also nil for a create aimed at another repository: the reconciler only asks
  # the session's own, and the same branch name there is somebody else's.
  def create_head_branch(command)
    segments_of(command).each do |segment|
      head = if gh_pr_create?(segment)
        named = segment.scan(REPO_FLAG_PATTERN).flatten.map { |repo| normalize_repo(repo) }
        next if named.any? && !named.include?(target_owner_repo)

        segment[CREATE_HEAD_FLAG_PATTERN, 1]
      elsif rest_pr_create?(segment)
        next unless rest_create_repos(segment).include?(target_owner_repo)

        segment[REST_HEAD_FIELD_PATTERN, 1]
      end
      return head.split(":", 2).last if head.present?
    end
    nil
  end

  # The PR URLs this transcript shows this session opening.
  # @return [Array<String>]
  def extract_pr_urls
    (urls_from_pr_create_results + urls_from_mcp_pr_create_results + urls_claimed_by_agent).uniq
  end

  # Evidence 1 and 3: the results of this session's own PR-creating commands —
  # `gh pr create`, and REST creates POSTing to a repo's `/pulls` collection.
  # A successful create vouches for any repo; a failed one vouches only for an
  # "already exists" URL on the session's own repo.
  #
  # What the creates in the command name — a `--repo` flag, or the endpoint a REST
  # create posts to — bounds what the result can vouch for. A command is a whole
  # shell script, so one result can hold URLs its create had nothing to do with:
  # `gh pr create --repo a/b && gh pr list --repo c/d` puts both repos' URLs in
  # one result, and without the bound the second repo's PRs would be adopted on
  # the strength of the first repo's create.
  #
  # For Claude the failure flag is the result's own is_error; for Codex it is
  # derived from the shell's exit code (see TranscriptHooks::CodexToolCallParser).
  # Either way it is ONE flag for the whole script, which is why
  # #create_exit_status_observed? decides whether it is about the create at all.
  #
  # A create that ran and vouched for no URL at all is noted in
  # #unresolved_creates on the way past: see there for what happens to it.
  def urls_from_pr_create_results
    return [] if pr_create_commands.empty?

    tool_results.flat_map do |result|
      command = pr_create_commands[result[:id]]
      next [] if command.nil?

      failed = result[:is_error] && create_exit_status_observed?(command)
      urls = if result[:text].blank?
        []
      elsif failed
        urls_from_failed_create(result)
      else
        urls_from_successful_create(result, command, capped: result[:is_error])
      end

      unresolved_creates[result[:id]] = command if urls.empty? && !failed
      urls
    end
  end

  # Creates that ran, were not seen to fail, and printed no PR URL this hook could
  # take — keyed by tool-call id, valued by the command.
  #
  # Session https://zimmer.tadasant.com/sessions/31733 is the shape: since `gh`
  # 2.106.0 a create prints its URL and then a seven-line `gh event listen` hint
  # on stderr, so `gh pr create ... 2>&1 | tail -2` returns two lines of hint and
  # the URL is never in the transcript at all. Nothing here can read a URL that
  # was not printed, so these are handed to Github::SessionPrReconciler, which
  # asks GitHub for the PR on the create's `--head` branch.
  def unresolved_creates
    @unresolved_creates ||= {}
  end

  # The URLs a create's output vouches for when the create ran.
  #
  # +capped+ says this is a create whose success is *inferred* — the script exited
  # non-zero, but not on the create's account (see #create_exit_status_observed?).
  # That is weaker evidence than a create the flag never contradicted, because the
  # line really did fail somewhere and nothing says the create was not part of it.
  # So it is held to three bounds the ordinary reading is not:
  #
  #   - **One URL.** One create opens one pull request. The same cap the MCP tier
  #     takes, and for the same reason: a line that ended in a failure can have
  #     printed anything into this blob.
  #   - **This session's repo, when the create named none.** `unbounded_create?`
  #     lets a `gh pr create` with no `--repo` vouch for any repo, because a create
  #     in a fork clone lands on a parent the command never mentions. Combined with
  #     the cap that would be a bound of nothing at all — `gh pr create --fill |
  #     tail -1; false` would record the first PR URL in the output whatever repo
  #     it belonged to, enrolling the session in another repository's comment and
  #     merge-conflict polling (#214). The unbounded licence is a *strong*-evidence
  #     licence; an inferred success does not get it.
  #   - **No listing on the line.** A `gh pr list` or a non-POST `gh api …/pulls`
  #     sharing a line with the create prints every open PR on the repo into this
  #     same blob, and on a failed line there is no telling which of them the cap
  #     will land on. Rather than record one arbitrarily, record nothing.
  #
  # Which URL the cap keeps is "the first this bound allows", and that is the
  # create's own only when nothing before it on the line printed one. Since a
  # listing is the shape that would, and it is excluded outright, what is left is
  # narrow enough for first-wins to be the right guess rather than a claim.
  #
  # A create the flag never contradicted keeps vouching for everything its own
  # repo bound allows, exactly as before — none of the three applies to it.
  def urls_from_successful_create(result, command, capped: false)
    return [] if capped && segments_of(command).any? { |segment| lists_pull_requests?(segment) }

    target_repos = unbounded_create?(command) ? nil : create_repos(command)
    unbounded = target_repos.nil? && !capped

    urls = pr_urls_with_context(result[:text]).map(&:first).select do |url|
      unbounded || same_repo?(url) || target_repos.to_a.include?(url_owner_repo(url))
    end

    capped ? urls.first(1) : urls
  end

  # Whether one command segment READS a repo's pull requests as a list: `gh pr
  # list`, or the `gh api repos/o/r/pulls` that is a GET rather than a create.
  # Not a single-PR read — `gh pr view <n>` prints the one PR it was asked for,
  # which is routinely the one the create beside it just opened (#620's own
  # shape), and excluding that would put the bug back.
  def lists_pull_requests?(segment)
    return true if unquoted(segment).match?(GH_PR_LIST_PATTERN)

    segment.match?(GH_API_PATTERN) && segment.match?(GH_API_PULLS_ENDPOINT_PATTERN) && !rest_pr_create?(segment)
  end

  # Evidence 3: the one URL a create that really did fail can still vouch for —
  # the PR that already exists for the branch we just pushed, which is ours.
  def urls_from_failed_create(result)
    pr_urls_with_context(result[:text]).filter_map do |url, preceding|
      url if preceding.match?(PR_ALREADY_EXISTS_PATTERN) && same_repo?(url)
    end
  end

  # Whether the script's exit status is a statement about its create at all.
  #
  # A tool result carries one error flag for the whole command, and a command is a
  # whole shell script. In a shell that flag is the status of whatever ran LAST:
  # `gh pr create ... | tail -1` reports tail's status, and `gh pr create ...; B`
  # reports B's. In both, the create's own status — success included — is thrown
  # away before Zimmer can see it. Only `&&` and `||` propagate a failure, and only
  # a create with nothing after it sets the status itself.
  #
  # Reading the flag across that boundary is the same mistake as reading a create
  # across one, which this hook has refused to do since #562: a POST in one segment
  # cannot vouch for a list in another. #620's second sighting is the failure
  # direction of it — an ordinary
  #
  #   gh pr create --repo owner/repo ... 2>&1 | tail -1; gh pr view --repo owner/repo ...
  #
  # where the create succeeded and printed its URL, the `gh pr view` after it was
  # missing its argument and exited 1, and the whole result was read as a failed
  # create. The PR was recorded nowhere, so no merge notification could reach the
  # session that opened it.
  #
  # Answered TRUE when it cannot be decided — a separator the split could not
  # recover reads as `nil`, which is "nothing follows". The question is only ever
  # asked to DISCOUNT a failure, so an unreadable command keeps the flag it was
  # given and records less rather than more.
  #
  # `any?`, so a command running two creates keeps the veto if either of them
  # could be what failed.
  def create_exit_status_observed?(command)
    segments_with_separators_of(command).any? do |segment, separator|
      next false if exit_status_discarded_after?(separator)

      gh_pr_create?(segment) || rest_pr_create?(segment)
    end
  end

  # Evidence 2: the results of this session's own MCP `create_pull_request`
  # calls. A GitHub MCP server opens a pull request through a structured tool
  # call, which reaches none of the command parsing above — the parsers' shell
  # views are shell-only by design — so before this tier such a PR could only
  # ever be recorded off the agent's prose, the weakest tier there is (#559).
  #
  # The tool call is the strong half of this evidence: its name says a pull
  # request was opened and its input names the repo, with no command line to
  # heuristic over. What the *result* looks like is the unverified half — every
  # server writes its own body — so nothing is assumed about it beyond the
  # envelope both runtimes wrap it in: the result is scanned for PR URLs exactly
  # as a shell create's output is, and one is recorded only if the guards below
  # hold. A server whose result carries no URL records nothing, which is the
  # right answer rather than a miss: there is no PR number to record.
  #
  # **One create opens one pull request, so its result vouches for at most one
  # URL** — the first on this repo, and no others. This is the guard the shell
  # tiers do not need and this one does. A create result is routinely the created
  # PR *serialized back*, `body` included, and a PR body written by the `open-pr`
  # skill cites other pull requests as a matter of course ("follows #305",
  # "supersedes <url>"). Without the cap, every same-repo URL the agent wrote into
  # its own body would be recorded as a PR this session opened, which is #214
  # with the session supplying the evidence against itself.
  #
  # First, because the created PR's own URL is what a result leads with: the
  # github-mcp-server shape puts `html_url` above `body`, and prose puts the URL
  # it is announcing before whatever it says about it. A server that prints a
  # cited PR ahead of the one it created would record the wrong one — a narrower
  # miss than adopting both, and the same trade the sibling comment hook makes
  # when it caps a listing at one line per posting segment.
  #
  # A failed call is not evidence: there is no "already exists" reading to make
  # here, because that one matches *gh's own* failure text and every server
  # writes its own. Such a PR is on this session's branch and repo, so the prose
  # tier remains its route. That rule holds only as far as the runtime reports a
  # failure, which on Codex is not at all — an exit code comes from an
  # `exec_command_end` line that a non-shell call never gets, so an MCP result
  # there always reads as a success. See `docs/limitations.md`.
  def urls_from_mcp_pr_create_results
    return [] if target_owner_repo.nil?
    return [] if mcp_pr_create_repos.empty?

    tool_results.filter_map do |result|
      next unless mcp_pr_create_repos.key?(result[:id])
      next if result[:is_error] || result[:text].blank?

      named_repo = mcp_pr_create_repos[result[:id]]
      next if named_repo && named_repo != target_owner_repo

      pr_urls_with_context(result[:text]).map(&:first).find { |url| same_repo?(url) }
    end
  end

  # Evidence 4: the agent's own prose claiming it opened a PR on this repo.
  # Deliberately limited to assistant messages — tool results are the world
  # talking (a `gh pr view` dump can quote anyone's "created PR <url>"), and user
  # messages include Zimmer's own PR notifications.
  def urls_claimed_by_agent
    return [] if target_owner_repo.nil?

    parser.assistant_texts.flat_map do |text|
      pr_urls_with_context(text).filter_map do |url, preceding|
        url if same_repo?(url) && preceding.match?(CREATION_CLAIM_PATTERN)
      end
    end
  end

  # Each GitHub PR URL in +text+, paired with the CLAIM_WINDOW characters
  # immediately preceding it — the run-up that has to vouch for the URL.
  #
  # @param text [String]
  # @return [Array<Array(String, String)>] [url, preceding_text] pairs
  def pr_urls_with_context(text)
    results = []
    position = 0

    while (match = GITHUB_PR_URL_PATTERN.match(text, position))
      window_start = [ match.begin(0) - CLAIM_WINDOW, 0 ].max
      results << [ match[0], text[window_start...match.begin(0)].to_s ]
      position = match.end(0)
    end

    results
  end

  # Whether +url+ points at the session's own repo. This qualifies the two weaker
  # kinds of evidence; it never stands in for evidence on its own.
  def same_repo?(url)
    return false if target_owner_repo.nil?

    url_match = url.match(%r{github\.com/([^/]+/[^/]+)/pull/\d+})
    return false unless url_match

    url_match[1].downcase.delete_suffix(".git") == target_owner_repo
  end

  def target_owner_repo
    return @target_owner_repo if defined?(@target_owner_repo)

    @target_owner_repo = extract_owner_repo_from_git_root&.downcase
  end

  # The runtime-aware view of this transcript's tool calls and results. The
  # Claude and Codex shapes both live in TranscriptHooks::ToolCallParser.
  #
  # Built over #own_parsed_transcript, so every one of the three evidence rules
  # sees only what this session wrote.
  def parser
    @parser ||= TranscriptHooks::ToolCallParser.for(session: session, parsed_transcript: own_parsed_transcript)
  end

  # The part of this transcript that is this session's own.
  #
  # For everything except a fork that is the whole thing. A fork is different:
  # ForkSessionService gives it a *copy* of the source session's conversation up
  # to the fork point, so the source's own `gh pr create` — its output, the
  # command that produced it, and any prose claiming it — is sitting in the
  # fork's transcript from the moment the fork exists. Reading it credits the
  # fork with pull requests the source opened, and `Session.with_github_prs` then
  # enrols both sessions in all three GitHub pollers: one review comment draws
  # two independent agent responses, and the merge and merge-conflict notices go
  # to both (#556, the shape #214 warns about).
  #
  # Dropping the copied prefix — rather than declining to record anything for a
  # fork at all, which is what a status-summary fork gets — is what keeps the
  # other half true. A user fork is a live working session that may go on to open
  # pull requests of its own, and those must still be recorded, or the fix would
  # silently switch off every GitHub integration for a session that really did
  # open the PR (#89). The fork point is the line between the two: evidence at or
  # before `forked_at_message_index` is the source's, evidence after it is the
  # fork's.
  #
  # A transcript shorter than the prefix it is supposed to carry leaves nothing,
  # which is the right answer rather than a fallback: there is no message here
  # this session is known to have written.
  def own_parsed_transcript
    @own_parsed_transcript ||= parsed_transcript.drop(session.inherited_transcript_message_count)
  end

  # The PR-creating invocations in this transcript — `gh pr create` and REST
  # creates alike — keyed by tool-call id (Claude tool_use ids / Codex call_ids).
  # Their results are what this hook treats as authoritative for "this session
  # opened this PR", and their command text is what bounds the repo a result can
  # vouch for.
  #
  # @return [Hash{String => String}] tool-call id => shell command
  def pr_create_commands
    @pr_create_commands ||= parser.shell_calls.each_with_object({}) do |call, commands|
      next unless creates_pr?(call[:command])

      commands[call[:id]] = call[:command]
    end
  end

  # The MCP `create_pull_request` calls in this transcript, keyed by tool-call id,
  # each mapped to the `owner/repo` its input names — or to nil when the input
  # names none this can read. The value bounds what that call's result may vouch
  # for, the way a create command's `--repo` or REST endpoint does; the key is
  # what pairs the call with its result.
  #
  # @return [Hash{String => String, nil}] tool-call id => downcased `owner/repo`, or nil
  def mcp_pr_create_repos
    @mcp_pr_create_repos ||= parser.structured_tool_calls.each_with_object({}) do |call, repos|
      next unless call[:name].match?(MCP_PR_CREATE_TOOL_PATTERN)

      repos[call[:id]] = create_repo_from_mcp_input(call[:input])
    end
  end

  # The `owner/repo` an MCP create names in its own input: `{owner: "o", repo: "r"}`,
  # which is github-mcp-server's shape, or a single `owner/name` slug under `repo`
  # or `repository`. Anything else — a placeholder, a name the input splits some
  # other way — reads as nil, which leaves the call bounded by the session's own
  # repo alone rather than by nothing.
  #
  # Both this bound and the same-repo guard on the URL apply, and each catches
  # something the other does not. Without the repo bound, a call opening a PR on
  # `other/proj` whose result happens to quote a `owner/repo` URL — a related PR
  # in the body it echoes back — would have that URL recorded as one this session
  # opened, which is #214 exactly. Without the URL guard, a result listing PRs
  # beside the one it created would hand over all of them.
  #
  # That makes this tier narrower than a shell create, which vouches for any repo
  # it names, and the asymmetry is deliberate. `gh pr create` is one known
  # program; `mcp__<server>__create_pull_request` is a *convention* matched across
  # servers Zimmer has not seen, whose input and output semantics are unverified.
  # Holding it to the session's own repo bounds what a server that does not mean
  # what this reads can cost, while still being far stronger evidence than the
  # prose it replaces.
  def create_repo_from_mcp_input(input)
    repo = MCP_INPUT_REPO_KEYS.filter_map { |key| input[key] if input[key].is_a?(String) }.first
    return nil if repo.blank?

    owner = input[MCP_INPUT_OWNER_KEY]
    slug = repo.include?("/") ? repo : (owner.is_a?(String) && owner.present? ? "#{owner}/#{repo}" : nil)
    return nil unless slug&.match?(STATIC_OWNER_REPO_PATTERN)

    normalize_repo(slug)
  end

  # Whether +command+ opens a pull request at all, by either route.
  def creates_pr?(command)
    unbounded_create?(command) || create_repos(command).any?
  end

  # Whether any segment of +command+ opens a pull request without naming the repo
  # it lands on. `gh pr create` from a fork clone does exactly that — the PR lands
  # on the parent repo, which the command never mentions — so such a create keeps
  # vouching for any repo, as it always has. A REST create is never unbounded: its
  # endpoint names the repo.
  def unbounded_create?(command)
    return false unless command.match?(GH_CREATE_INVOCATION_PATTERN)

    segments_of(command).any? do |segment|
      gh_pr_create?(segment) && !segment.match?(REPO_FLAG_PATTERN)
    end
  end

  # Every repo the creates in +command+ name: the `--repo` of a `gh pr create`
  # segment, and the `/pulls` endpoint of a REST create segment. Read per segment,
  # so a `--repo` belonging to some other subcommand on the line cannot bound a
  # create, and a create in one segment cannot vouch for a list in another.
  #
  # The flag is read off the raw segment while the create is read off the unquoted
  # one, and the asymmetry is deliberate: `--repo "owner/name"` is a quoted *value*
  # that the create needs, where `gh pr create` inside quotes is somebody else's
  # argument.
  #
  # @return [Array<String>] downcased `owner/repo`, possibly empty
  def create_repos(command)
    return [] unless command.match?(GH_CREATE_INVOCATION_PATTERN)

    segments_of(command).flat_map do |segment|
      if gh_pr_create?(segment)
        segment.scan(REPO_FLAG_PATTERN).flatten.map { |repo| normalize_repo(repo) }
      elsif rest_pr_create?(segment)
        rest_create_repos(segment)
      else
        []
      end
    end.uniq
  end

  # Whether one command segment runs `gh pr create`, read against what the segment
  # runs rather than what it quotes (see GH_PR_CREATE_PATTERN). Memoized alongside
  # the split, since a transcript is rescanned on every broadcast and both
  # `unbounded_create?` and `create_repos` ask the same question of every segment.
  def gh_pr_create?(segment)
    @gh_pr_create ||= {}
    @gh_pr_create.fetch(segment) { @gh_pr_create[segment] = unquoted(segment).match?(GH_PR_CREATE_PATTERN) }
  end

  # Whether one command segment opens a pull request through the REST API: it runs
  # `gh api`, it addresses a repo's `/pulls` collection, and it POSTs. An explicit
  # method flag is authoritative — `-X GET` on that endpoint is a list, fields or
  # no fields — and without one, a field flag is what turns `gh api` into a POST.
  def rest_pr_create?(segment)
    return false unless segment.match?(GH_API_PATTERN)
    return false unless segment.match?(GH_API_PULLS_ENDPOINT_PATTERN)

    method = segment[HTTP_METHOD_FLAG_PATTERN, 1]
    return method.casecmp?("POST") if method

    segment.match?(GH_API_FIELD_FLAG_PATTERN)
  end

  # The repos a REST create segment names. Every `/pulls` endpoint in the segment
  # counts, because the first one is not reliably the one being posted to (a
  # `-f body="see repos/c/d/pulls"` puts another repo's path in front of it).
  #
  # A slug the text cannot resolve — `gh`'s `{owner}/{repo}` placeholders, or a
  # shell variable — is `gh`'s stand-in for the clone's own remote, so that is what
  # it resolves to. When the clone is not a GitHub repo there is nothing to resolve
  # it to and nothing to bound the result with; the segment then names no repo,
  # which leaves it as no evidence at all rather than as evidence for every URL in
  # its output.
  def rest_create_repos(segment)
    segment.scan(GH_API_PULLS_ENDPOINT_PATTERN).flatten.filter_map do |slug|
      slug.match?(STATIC_OWNER_REPO_PATTERN) ? normalize_repo(slug) : target_owner_repo
    end.uniq
  end

  # The commands inside one shell command, memoized: a transcript is rescanned on
  # every broadcast, and each of `creates_pr?`, `unbounded_create?` and
  # `create_repos` asks for the same split.
  def segments_of(command)
    segments_with_separators_of(command).map(&:first)
  end

  # The same split, with each command's trailing separator — which is what
  # #create_exit_status_observed? reads. Memoized here rather than in
  # #segments_of, so the two views share one split of each command.
  def segments_with_separators_of(command)
    @segments_with_separators_of ||= {}
    @segments_with_separators_of[command] ||= shell_segments_with_separators(command)
  end

  def normalize_repo(repo)
    repo.downcase.delete_suffix(".git")
  end

  # The `owner/repo` a PR URL belongs to.
  def url_owner_repo(url)
    match = url.match(%r{github\.com/([^/]+/[^/]+)/pull/\d+})
    match && match[1].downcase.delete_suffix(".git")
  end

  # Every tool result in the transcript, so extract_pr_urls stays runtime-agnostic.
  #
  # @return [Array<Hash>] each { id: String, text: String, is_error: Boolean }
  def tool_results
    parser.tool_results
  end

  # Extract owner/repo from the session's git_root URL
  # @return [String, nil] The owner/repo string (e.g., "owner/repo") or nil if not a GitHub URL
  def extract_owner_repo_from_git_root
    git_root = session.git_root
    return nil if git_root.blank?

    # Handle HTTPS URLs: https://github.com/owner/repo.git or https://github.com/owner/repo
    if git_root.match?(%r{github\.com/})
      match = git_root.match(%r{github\.com/([^/]+/[^/]+?)(?:\.git)?(?:/|$)})
      return match[1] if match
    end

    # Handle SSH URLs: git@github.com:owner/repo.git
    if git_root.match?(/git@github\.com:/)
      match = git_root.match(%r{git@github\.com:([^/]+/[^/]+?)(?:\.git)?$})
      return match[1] if match
    end

    nil
  end
end
