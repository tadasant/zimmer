---
title: Live Mode
description: One continuous conversation with Zimmer, typed or spoken, run by a fast OpenAI model that answers quick things itself and hands everything slower to background sessions.
---

A session is an agent working on one job. Sometimes you want something else: to think out loud, ask
what is going on, and kick off work as it occurs to you, without writing a prompt for each piece.
That is what Live Mode is for. It is **one continuous conversation** with a fast model that answers
quick things itself and hands anything slower to Zimmer's own [MCP surface](/extend/mcp-server/).
It starts a background session, says that it has, and checks back on it when you ask.

You can type or talk. Voice is not a separate mode with its own thread: **Enable voice**, next to the
composer, turns voice on in the conversation you are in, and **Type instead** turns it off again.
The thread carries both. Spoken turns are transcripts beside the typed ones.

| | Typed | Voice on |
| --- | --- | --- |
| Model (default; [tunable](#live-settings)) | `gpt-6-luna`, Chat Completions, `reasoning_effort: "none"` | `gpt-realtime-2.1-mini`, Realtime API |
| Where it runs | a job on the server | the browser's WebRTC or the phone's WebSocket connection to OpenAI |
| How it answers | longer answers, lists, snippets, links, light markdown | short spoken turns, nothing read out that is meant to be seen |
| Agent root | `live-mode` | `live-mode` |

You enter it from the main screen: **Live Mode** beside **New Session**, or the chat button and the
menu on a phone. `/live` has it as well, plus whether the OpenAI key is set.

## One conversation

Live Mode has one current conversation. Opening it resumes that conversation; **New conversation**
ends it and starts a fresh one, typed. An ended conversation can be gone back to, which
[moves which one is current](#going-back-to-a-conversation) rather than opening a second. The
database enforces this with a unique index over open
conversations, so two starts racing cannot leave two current threads. Ended conversations stay
readable, including those from the retired `live-voice` root. The migration that folded voice into
Live Mode (`UnifyLiveModes`) ended any that were still open rather than deleting them.

`mode` on the record is `text` or `voice`: how the conversation runs right now. Switching it
(`POST /live_conversations/:id/mode`) changes the model too, because each path has its own, and
nothing else. The thread, the enabled MCP servers and the instructions stay as they were. While
voice is on, typed messages are refused, because the call holds the conversation and would never
hear a reply written behind its back. While it is off, no Realtime secret is minted. A call that is
already connected when voice goes off elsewhere can still record its last lines and finish a tool
call.

A conversation is its own record (`LiveConversation`, with `LiveConversationTurn` rows), not a
[session](/sessions/lifecycle/). A session is an agent process: it is spawned, heartbeated, swept
when its start stalls, and reaped with its clone. A live conversation has no process for any of that
to manage. What it shares with sessions is what it delegates to them.

Its lifecycle is short: `preparing` while Zimmer reads its agent root's AGENTS.md, then `active`,
then `ended`. It goes to `failed` when the instructions cannot be read, and the reason is shown on
the page. One more, `standby`, is kept ready for the next New and is nobody's until then
([Standby](#standby)). `ended` is not final: going back reopens the same row, so its id, its thread and the
sessions it touched are all still there. `failed` is final.

A new conversation skips `preparing` when an earlier one on the same root was prepared. It starts
`active` on that one's instructions and on the tool lists it holds for the root's default servers,
and `LiveConversationPrepareJob` reads both again in the background (`refresh: true`). A default
server the earlier conversation had no tools for is tried there too, and enabled if it answers. A
call can mint its secret at once rather than wait on the read. Preparing lists every default
server's tools, and a server on a machine that is offline takes its whole 5 s connect timeout to say
so. A default server that still cannot start is named on the page, as preparing names it. Only a
conversation with no earlier one on its root that read its instructions goes through `preparing`.

### Going back to a conversation

Say "go back to my last conversation" on a call, or press **Go back to this conversation** on an
ended thread, on the web or the phone. The conversation being left ends, the target becomes current,
and you can go back the same way, so starting a new conversation never loses the old one.

`LiveConversations::Switch` does this, and every surface goes through it: the live model's
`switch_live_conversation`, `action_live_conversation`'s `switch`, `POST /api/v1/live_conversations/switch`
and the web button.

- **Which one.** With no id, the conversation ended most recently that has anything in it. That is
  what "go back" means, so it needs no list, and a second "go back" undoes the first. An explicit id
  is any conversation from `list_live_conversations`.
- **One open, always.** The switch locks the open rows and the target in one ordered statement, ends
  what is open and reopens the target in one transaction. The unique index catches whatever the
  locks cannot see. Two racing switches to one place come out as a switch and a no-op; to different
  places, the last one wins.
- **Refused, with nothing moved.** A target that does not exist, a `failed` one, one from the
  retired `live-voice` root, or Live Mode being unavailable. So is a stale selection: a caller passes
  `from_id`, the conversation it believes is current, and if another one is current by then it is
  told so instead of ending something it cannot see (`0` means it believes nothing is open, and a
  value it cannot read counts as stale). The target already being current is a no-op.
- **What comes back.** The thread, and its own MCP servers less any the catalog has dropped. It
  takes the mode of the conversation being left, so a call stays a call. It is usable at once: the
  instructions and tool lists it had are good enough for a call that cannot wait, and they catch up
  with the catalog in the background (`LiveConversationPrepareJob` with `refresh: true`). A read that
  fails there changes nothing. One that ended before it ever read its instructions goes through
  `preparing`.
- **A reply in flight.** The reply job looks before every round and every tool call, and stops once
  its conversation is no longer active. An answer already on its way lands on the old thread, where
  it is read on return. If the thread was left on a typed line nobody answered, going back to it typed
  gets that line its answer. A reply still running when you go back keeps its claim, so a second one
  cannot start beside it.
- **Background sessions** are not touched. A session reports nothing into a conversation: the live
  model checks on it with `get_session`, whichever conversation it is in, so no result can land on
  the wrong thread or be lost by a switch. `live_conversation_id` on a delegated turn is provenance
  only. A call's recap carries what was said and not the tool calls, so it also lists the sessions
  the thread has touched, which is how a reopened call knows what it set going.

**A call follows the current conversation.** Moving a call means reconnecting it. `session.update`
can replace a Realtime session's instructions and tools, but nothing removes what the session has
already heard, so the old thread would stay in the model's context. A new session starts from the
new conversation's own recap, the same way a dropped call comes back. A tool call that switched
answers `switched_to`, and the client sends nothing more down that socket. While a call is up it
also asks which conversation is current every 5 seconds, so it follows a move made somewhere else,
including a new voice conversation started on another device. A call never turns voice on over
someone typing: if the current conversation is typed, the call ends and says why. The car treats that
as a drop and calls back, because in the car the driver is the one talking.
The new call opens with a line nobody said, kept off the thread, so the model says where it picked
up rather than leaving you in silence. Mute carries over and no hang-up sound plays. On the phone the
microphone stays open and the call never goes idle.

A client that does not send `reattaches` on `tool_calls` is refused the switch, because it would
carry on talking on a conversation that had ended. Web thread pages follow the same move from the
header broadcast, unless a message is being typed, in which case the header links to the current
conversation. A write that still reaches the old conversation is refused with a 409.

## The agent root is the system prompt

Live Mode has one agent root in the catalog, `live-mode`, whose **AGENTS.md is the model's
instructions**, typed or spoken. Starting a conversation fetches that file: a shallow, blobless
clone with no checkout, then `git show` of the file, with the same stall detection as a session
clone (`LiveConversations::RootInstructions`). CLAUDE.md is accepted when a root ships only that.
The page says which commit the instructions came from.

The root can also ship one **style file per mode** beside it: `modes/text.md` for how to answer when
typed, `modes/voice.md` for how to answer out loud. Both are optional and read in the same fetch,
and they are kept on the conversation (`mode_instructions`), so a switch mid-conversation needs no
second fetch. A blank file counts as missing.

The model is told, in this order:

1. the root's AGENTS.md;
2. a short section Zimmer writes about mechanics only it knows: that the conversation can be typed
   or spoken and which it is now, the functions, how to [find an earlier session](#finding-an-earlier-session),
   the conversation's URL — and, when the client that
   last drove the conversation is CarPlay, one line saying the person is in a car and naming the
   [CarPlay fit](/sessions/carplay-fit/) filter and action. Zimmer states the fact; the root's
   `modes/voice.md` is where what to do about it lives;
3. **Right now: typed** or **Right now: spoken**. This is the root's style file for the current mode,
   or Zimmer's short default for that mode (`LiveConversations::MODES`) when the root ships none. It
   comes after AGENTS.md and says it takes precedence on style, so an AGENTS.md written with one mode
   in mind does not outvote the mode the conversation is in. The page's header says when the
   default is in use;
4. for a voice call only, a recap of the last thirty lines, because a new Realtime session remembers
   nothing. That is true whether it is reconnecting or the conversation was typed until a moment ago;
5. **Your scratchpad**: the conversation's [scratchpad](#the-scratchpad), on every turn, typed and
   spoken, empty or not;
6. the [Live mode guidance](#live-mode-guidance), when there is any.

All of it is rebuilt every time it is used (`LiveConversations::SystemPrompt`). A typed reply builds
it for each request, and a voice call builds it when its secret is minted and for every
`session.update`. So a switch shows up in the very next answer.

The root's default MCP servers are the conversation's starting tool set. If the catalog has no
`live-mode` root, Live Mode is **off** and says so: on `/live`, on its start page, in
`GET /api/v1/live` and in `get_live_conversations`. It does not crash. Live Mode reads no other
root, so a `live-voice` root left in a catalog is ignored.

## The tool bridge

The model can call seven kinds of function (`LiveConversations::ToolBridge`):

- **`zimmer(tool, arguments)`**, which calls one of Zimmer's own MCP tools in-process. This is the
  delegation path: `quick_router` or `start_session` to start work, `get_session` to check on it,
  `action_session` to follow up. It exists when the conversation has one of Zimmer's own catalog
  servers (`zimmer`, `zimmer-*`), scoped to the tool groups that server's URL names. It is one
  gateway rather than one function per tool because the default surface's definitions come to about
  200 KB, too much for a realtime model to carry on every turn. The gateway lists each tool in one
  line, and `describe_zimmer_tool` returns any tool's full schema. The Live Mode root's own entry is
  meant to be `zimmer-live`, which names the [`live_mode` group](#the-live_mode-surface).
- **`list_mcp_servers`, `enable_mcp_server`, `disable_mcp_server`**, through which the model manages
  its own catalog servers. This is the self-enable path, and it is **off** unless you turn on
  [Attach MCP servers](#self-enabling-a-catalog-server).
- **`<server>__<tool>`**: every tool of every enabled non-Zimmer server, called directly. Off with the
  self-enable path.
- **`get_live_settings`, `update_live_settings`**: its own [settings](#live-settings) and guidance,
  always present. "Talk faster" or "from now on, always…" becomes a change the live agent makes
  itself.
- **`list_live_conversations`, `switch_live_conversation`**: [going back](#going-back-to-a-conversation),
  always present, whatever servers are enabled. The list is at most three short names to say aloud,
  taken from the first thing said in each thread, because nothing sets a conversation's `title`.
  These are functions of their own because `action_live_conversation` is opt-in and withheld from
  the `zimmer` gateway: a model holding it could also end its own conversation for good.
- **`hang_up`**: [hanging up by voice](#hanging-up-by-voice). Voice only: a call's tool list carries
  it and a typed reply's does not, because there is no call to end.
- **`scratchpad`**: the conversation's own [scratchpad](#the-scratchpad), always present, typed and
  spoken. It takes no conversation id, so it can only reach this conversation's notes.

```mermaid
flowchart LR
  subgraph Client["Browser / phone"]
    UI["Thread page"]
    Dock["Call dock (voice on)"]
  end
  subgraph OpenAI
    Chat["Chat Completions<br/>gpt-6-luna"]
    RT["Realtime<br/>gpt-realtime-2.1-mini"]
  end
  subgraph Rails["Zimmer"]
    Job["LiveConversationReplyJob"]
    Bridge["ToolBridge"]
    Mcp["Zimmer MCP tools<br/>(in-process)"]
    Cat["CatalogServer<br/>stdio / remote"]
    Mint["RealtimeSession<br/>client secret"]
  end
  UI -- "typed message" --> Job
  Job <--> Chat
  Job --> Bridge
  Dock -- "WebRTC audio + events" <--> RT
  Dock -- "function_call → POST tool_calls" --> Bridge
  Dock -- "POST client_secret" --> Mint
  Mint --> RT
  Bridge --> Mcp
  Bridge --> Cat
  Mcp -- "start_session / quick_router" --> Sessions["Background sessions"]
```

### The `live_mode` surface

The `live_mode` tool group is Live Mode's whole Zimmer surface: six tools instead of about thirty.
`zimmer-live` (`/mcp?tool_groups=live_mode`) is the catalog entry that names it. Four of the six are
narrowed variants of the full tool, with the same name and the same action bodies, like the
`self_session` variants:

| Tool | On `live_mode` |
| --- | --- |
| `quick_router` | `LiveModeQuickRouter`. Takes `prompt` and nothing else: no scheduling class, context, sync wait or idempotency key. It is the only way to start work, since there is no `start_session`. |
| `get_user_view` | `LiveModeGetUserView`. `order` defaults to `last_touched`. It takes `status`, `carplay_fit`, `order`, `page` and `per_page`. `order: "board"` reads [Your board](/sessions/board-v2/)'s order, as the full tool's default does; `order: "last_changed"` reads the Last Changed view. |
| `quick_search_sessions` | `LiveModeSearchSessions`. Searches titles and metadata only, always includes archived sessions, always `match: "all_words"`, and returns short rows. There is no `search_contents`. |
| `get_session` | As it is. |
| `action_session` | `LiveModeActionSession`. `follow_up` (with `force_immediate`, and no goal or sync), `archive` (never forced), `unarchive` and `set_carplay_fit`. |
| `send_push_notification` | As it is, and only while [push is on](/operate/reaching-the-operator/). It answers "queued", with how recent iPhone pushes fared. |

The bridge reads the group off the catalog entry's URL in-process, so the live model cannot write
its own `?tool_groups=`. Everywhere else a tool group is only a scoping boundary, because the fleet
shares one API key. For what the live model does on its own, it is a real one. It does not bound
what an agent the model starts through `quick_router` can do: see
[limitations](/limitations/#live-modes-narrow-surface-waits-on-a-catalog-change).

**Merging is never a follow-up.** `authorize_merge` is the only route, and needs one fresh yes to merging
a PR Zimmer named. `action_session` `follow_up` and `quick_router` both refuse a prompt carrying the
`[HUMAN-AUTHORIZED MERGE]` marker, in any spelling inside brackets, and say to use `authorize_merge`.
Both descriptions say so in their first sentence.

Each tool's description reaches the model as one line, its first sentence cut to 160 characters. So
each `LiveMode*` description leads with what matters: "never a merge", or "cannot search what was
said".

Anything outside the surface about the work (how a session is set up, its schedule) goes to
`quick_router` in the person's words. Zimmer's mechanics section tells the model so when the
conversation has no `start_session`. A domain group outranks the composite, as it does for
`self_session`: a conversation that still holds the full `zimmer` entry gets the full tools.

The `gpt_live_claude` engine gets the same surface: its Claude half (`ClaudeDelegate`) calls tools
through this same `ToolBridge`, and the GPT-Live front end has no tools of its own.

### Delegating, and when not to

The agent root's AGENTS.md owns the policy. The intended shape, which Zimmer's own section repeats in
one line, is this: anything that takes more than about five seconds becomes a background session,
and the live model stays responsive. The sessions it starts are ordinary sessions on the board.

Every session the live model starts, follows up or routes is told where the request came from. The
[turn-source note](/sessions/turn-sources/) reads `live_voice` or `live_text`, from the
conversation's mode when the tool runs, and names the client that last drove the conversation
(`live_conversations.client_surface`: web, ios, carplay or mcp). The background agent can then keep
what it reports back short enough for the live model to say aloud.

### Work coming back by itself

What a conversation starts comes back to it without being asked after. Starting a session
(`quick_router`) or messaging one (`follow_up`) subscribes the conversation to that session's [MCP
events](/extend/mcp-server/#mcp-events-what-sessions-do-as-events), for three days from the last time it
was started or messaged there (`LiveConversations::BackgroundResults`). Only that session's: Live Mode
deals with one boundary, the way a parent session does. What the sessions under it do is theirs to report
up, and Live Mode hears it when the session it started reports.

| What the session Live Mode started or messaged does | Brought up |
| --- | --- |
| Reports with `message_parent` | Yes, in its own words |
| Fails | Yes |
| Rests in `needs_input` | Yes, if it is still there when the conversation is next answered |
| Is archived | Yes |

A router usually archives once it has started a worker, so "finished" from a router can mean "routed".
Its report is the answer. A session that reported `done` or `question` does not come back a second time
for stopping, until somebody messages it again; it does for failing. A session's newer state replaces its
older one not yet said.

**A new conversation severs the ties.** Results come back only to the conversation that started or
messaged the session, and only while it is open. Nothing carries over to the next conversation, and an
ended one hears nothing more.

**It is said on your next turn, never in the middle of a silence.** A typed reply and a GPT-Live
delegation put what is waiting on the thread before the model is asked. During a call the client learns
that something is waiting from the poll it already makes every five seconds, claims it (`POST
/live_conversations/:id/background_results`) while nothing is being said, heard or run, and hands it to the
voice model as context that asks for no speech: `session.thinking.append` on GPT-Live, a `system`
conversation item on Realtime. The web dock and the iOS app, phone and CarPlay, do this; an iOS build from
before it hears a result on the next thing it delegates, or the next typed turn.

**Once.** A claim gives a result to one answer or one call, and repeating a claim gives the same answer. A
typed or delegated result counts as said when that answer is given, and one that failed gives it back. On a
call, the client reports that its model has the result, and it counts as said when the assistant answers you
after you have spoken since; a call that dropped before then leaves it for the next one. Claude is told which
results the call's voice already has. Only a line a signed-in person wrote uses a result up. A result is dropped if its session has moved on, or you asked about that session here, before
it was offered, and if a day passes.

What the model is given is a headline and at most 700 characters: the session's own report, its current
status summary, or its last message. It is on the thread as a `background_results` tool turn, which the
page shows as **Came back**. It is agent-written text and is treated as a tool result: never a `user` turn,
so it is nobody's words, records no human message, does not make the conversation agent-written, and cannot
answer a merge question. Every line of it is quoted, and the model is told not to raise it in an answer that
asks whether to merge. `/supervisor/live_background_results` lists every one with what became of it.

### Answering a session counts as yours

When you answer a session through Live Mode, typed or spoken, the session's
[human messages](/sessions/hierarchy-and-human-messages/#the-live-mode-channel) record it as yours,
on channel `live_mode`. A session that only acts on a human's say-so, such as one that closes issues
or merges, can then act on what you said in the car without you retyping it at a screen.

The record holds what you said, and what the live model sent beside it. Who you are comes from where
you signed in: each line you type or say is stamped with its author by the web page or by the iOS
app's connection acting as you (`live_conversation_turns.author`). A line written by
`action_live_conversation` over MCP has no author. A conversation holding such a line never records,
and neither does any conversation while the Live mode guidance was last written by an agent session.
A delivery more than five minutes after your last line records nothing either. A conversation that
had a typed line before this was recorded stays barred, so start a new one; old spoken lines do not
bar it. When a delivery is not recorded as yours, the live model is told why and says so.

To merge, the live model uses `authorize_merge`, the iOS app's Merge by voice: Zimmer names the PR, and
one clear yes from you sends the merge, whether you give it to the assistant's own "want to merge it?"
or to the one question Zimmer composes. See
[Merging by voice](/sessions/hierarchy-and-human-messages/#merging-by-voice-live_modeauthorize_merge).
When the PR is held by a session on another Zimmer that a session here drives, the model passes the
PR's URL as `pr_url`: the question and the yes are the same, and Zimmer sends that deployment a signed
approval for that commit. See [Merge approvals across deployments](/auth/merge-attestations/).

### Telling a session something

The live model sends anything for an existing session with `action_session` `follow_up`, and Zimmer's
section of its prompt says that is the only way. A session asleep on its own wake-up looks the same
before and after: `waiting`, and "Paused … asleep until" a time. That pause holds back the
schedulers, not a message. A follow-up wakes the session for one turn straight away, and it goes back
to its wait once it has answered.

So the live model says the message is sent, then checks back with `get_session` and
`transcript_last_messages: 2` and tells you what the session said. `Dormant because:
follow_up_resleep` means the session has answered. It does not reach for `start_now`, `restart` or
`force_start` to deliver anything. Those refuse a sleeping session, and their refusals say to
send a follow-up instead, and whether the last one was already answered.

The model sees at most the first 12,000 characters of any tool result
(`LiveConversationTurn::MODEL_OUTPUT_LIMIT`); the full output stays on the turn for you. A cut
result ends with a note giving the shown and total sizes and telling the model to ask for less rather
than repeat the call. `get_session` puts a requested transcript slice near the top, and on this path
Zimmer caps the slice at 6,000 characters (`ToolBridge::LIVE_TRANSCRIPT_MAX_CHARS`, the smaller of
that and any `transcript_max_chars` the model passed). A capped read keeps the newest messages, so the
session's latest message falls inside the first 12,000 even when its goal, hierarchy and message
record are large, or its last messages are long.

### Finding an earlier session

People ask for a session the way they remember it: "the one where we diagnosed the live mode
failure". That is usually finished work, and finished work has archived itself. `quick_search_sessions`
defaults suit an agent's duplicate check instead: archived sessions are left out, and the query is
one literal phrase, so "diagnose live mode" does not match "Diagnose failed Zimmer live mode voice
session".

On the [`live_mode` surface](#the-live_mode-surface) the search is `LiveModeSearchSessions`. It
always includes archived sessions and always matches every word in any order, whatever the model
passes. It has no transcript scan: from Live Mode that scan was used for paraphrases, which an
exact-phrase scan cannot match, and one conversation ran thirteen empty multi-word scans. An empty
answer says it is not proof, and says to try other words or hand the question to `quick_router`.
Every other caller of `quick_search_sessions` keeps its defaults.

A conversation still on the full `zimmer` entry gets the full tool, with its own defaults and nothing
filled in. The mechanics section then tells the model to pass `show_archived: true` and
`match: "all_words"`, and to use `search_contents: true` to search what was said. Either way it adds
that an empty answer is not proof. The full tool's notes say how many more sessions match but were
kept out by the archived default or by `carplay_fit`, and a phrase that found nothing says how many
sessions contain all of its words. A transcript search that found nothing says which match mode it
used, carries the same archived and `carplay_fit` notes (counted on title and metadata, which is the
part that is cheap to count), and for a multi-word phrase says to retry with `match: "all_words"` or
one distinctive word before paging back with `scan_cursor`. That last line matters more here than
anywhere: Live Mode's model sees each Zimmer tool's description cut to its first sentence, so the
result text is the only place this reliably reaches it. On CarPlay, the [CarPlay fit](/sessions/carplay-fit/) line points
the filter at `get_user_view` triage and tells the model to leave it off a search for a particular
session, because a session marked `laptop_only` still exists.

### Reading the board

"What needs me?" in Live Mode, typed or spoken, is one call. Zimmer's mechanics section tells the
model to call `get_user_view` with `order: "last_touched"` and `carplay_fit: "not_laptop_only"`:
the sessions the person touched most recently first, without the rows that need a screen or a
keyboard. The answer says how many rows the filter left out and what kind they were, for example
"9 laptop-only (4 a credential, 3 manual steps, 2 no reason given)", and tells the model to say both.
A filter that drops every row says the board is not empty, rather than that it is. This is on
`get_user_view` for every caller, not only Live Mode. On the `live_mode` surface `last_touched` is
the tool's own default. The person does not have to name either knob. The model drops one only when they ask for the board's own order or for everything.

The CarPlay filter is the default on a typed conversation too, not only in the car. That is what was
asked for: Live Mode is the hands-busy surface, and the laptop already has the dashboard. The line is
Zimmer's, so it holds whatever the `live-mode` root's own style files say.

### Self-enabling a catalog server

**Off by default.** The **Attach MCP servers** setting (`direct_servers_enabled`, under Tools on Live
settings) is `off` unless you change it. Off, the bridge offers no `list_mcp_servers`,
`enable_mcp_server` or `disable_mcp_server`, and no `<server>__<tool>` functions, even for servers a
conversation enabled earlier. A call to one is refused with a sentence telling the model to use
`quick_router`. Without this, the live model could attach any available catalog server to itself:
Gmail with send, or a `zimmer-*` entry wider than the one it was given. The live model cannot turn the
setting on. `update_live_settings` refuses it, as it refuses the spend caps, and so does
`action_live_settings` over MCP, so an agent the live model starts cannot turn it on either. The
Live settings page and `PATCH /api/v1/live/settings` can.

With it on, when the live agent keeps reaching the same capability through a background session, it can call
`enable_mcp_server` with that server's catalog name and call the server's tools itself. That costs
one hop instead of a session. Enabling lists the server's tools once and keeps them on the
conversation (`mcp_tool_cache`), so building the function list never has to start the server. A
voice client is handed the new tool list and sends a `session.update`. Live Mode picks it up on its
next request. A conversation enables at most eight servers and exposes at most 80 direct tools.

The bridge runs on the server because nothing else can. Most catalog servers are `npx` stdio
processes or need credentials, and neither the browser nor OpenAI can run or hold those.

- **Remote servers** are reached with the URL, headers and OAuth token `McpServerEndpoint` resolves.
  These are the same ones MCP Apps uses.
- **Stdio servers** are spawned for one call and closed after it. Their environment is the server's
  own catalog `env` (interpolated through the secrets chain) plus `PATH`, `HOME`, `LANG`, `LC_ALL`,
  `TMPDIR` and `USER`. It is never the Rails environment, which holds the database password and every
  API key.

Every call is recorded as a `tool` turn with its arguments and output. The page shows it collapsed,
for example as `zimmer → quick_router`.

## Typed

A typed message becomes a `user` turn and enqueues `LiveConversationReplyJob` on the `inference`
queue. The job claims the conversation (`responding_since`, under a row lock), replays the last 80
turns to Chat Completions with the bridge's tools, and runs any function calls. It feeds the results
back and repeats until the model answers in words, giving up after eight rounds. A message typed
while a reply is running is answered by the same loop. Turns reach the page over Turbo Streams.
Nothing is stored at OpenAI: the thread is replayed from Zimmer's own rows every time.

## Voice

Audio never passes through Zimmer:

1. **Enable voice** switches the conversation to voice and starts the call in one press; **Talk**
   reconnects one that is already in voice. Either way the browser asks Rails for a client secret (`POST /live_conversations/:id/client_secret`). Rails
   calls OpenAI's `POST /v1/realtime/client_secrets` with the whole session config: model,
   instructions, tools, `gpt-4o-mini-transcribe` transcription, `semantic_vad` turn detection, and
   the voice (`marin`, or `LIVE_VOICE_VOICE`). The secret lasts ten minutes and the real key never
   leaves the server.
2. The browser opens WebRTC to OpenAI with that secret: an SDP offer to `/v1/realtime/calls` and the
   `oai-events` data channel.
3. On `response.function_call_arguments.done` it relays the call to `POST tool_calls` and sends the
   output back as a `function_call_output` item. When that response's `response.done` arrives and
   every result is in, it sends exactly one `response.create`. A response the person talked over
   (`cancelled`) gets no `response.create`. One cut short (`incomplete`) does: see
   [the voice output cap](#the-voice-output-cap).
4. Finished transcript lines (`conversation.item.input_audio_transcription.completed` and
   `response.output_audio_transcript.done`) are posted as turns, so the thread on the page and in
   the API carries what was said.
5. Talking over a reply needs nothing from the browser. Over WebRTC OpenAI holds the audio, knows
   how much has played, and stops and truncates it itself.

### Listening: which lines get an answer

An open microphone hears more than the person talking to Zimmer: a passenger, the radio, a
conversation across the room. **Listening** (a [Live setting](#live-settings)) picks what the call
answers:

| Mode | Answers | For |
| --- | --- | --- |
| Always | every line it hears | a private space, the car |
| Wake word (default) | a line that says "Zimmer", anywhere in it, or a follow-up within ten seconds of the last line kept or spoken | a room with other people in it |
| Dynamic | the same, or a line a text model judges was said to Zimmer | the same, without the wake word |

In Always, OpenAI's turn detection starts each reply itself. In the two gated modes, Zimmer builds
the call with `create_response: false` and `interrupt_response: false`, so turn detection does
neither. Each finished user line goes to `POST turns`, and `LiveConversations::Listening` decides.
A line that repeats Zimmer's last reply is its own voice coming back through the speaker, and is
dropped first. The wake word is a match on the transcript. The follow-up window means "yes" to a
question, or the second half of a sentence split at a pause, does not need the wake word. Dynamic
sends the line to the text model (`reasoning_effort: "none"`, a three-token answer) along with the
last six lines of the thread, so an answer to Zimmer counts and two people talking to each other
don't. If the judge cannot be reached (two seconds to connect, six to answer), the line is answered.
A kept line is written to the thread, and the client sends `response.create`. A dropped line, or one
that could not be transcribed, is not written anywhere, and the client deletes it from the call with
`conversation.item.delete`, so it never colours a later reply.

Gating needs a client that does its half. A client says it does with `listening_modes` on
`client_secret`, `session_update`, `tool_calls` and gated `turns`. Without it, an iOS build from
before Listening for instance, the call answers everything whatever the setting says. Which mode a
call is in follows from what OpenAI applied: `client_secret` answers `listening`, and after that the
client reads `create_response` from each `session.created` and `session.updated`. A refused
`session.update` does not leave the client thinking the call is gated when it isn't.

**The car always answers.** A call whose requests say `carplay` is built as Always, whatever
Listening says (`LiveConversations::Actions`). The car is one driver in a private space. A gated
mode there drops lines without a sound, and the call sits on Listening as though it never heard.
A call handed from the phone to the car mid-call becomes Always with the `session_update` the
hand-over sends.

**A call that has been on the car stays on Always until it hangs up**, on the phone too
(`live_conversations.car_call`). When the car disconnects, the call carries on through the phone
with no word to the person, and they are still talking the way they were in the car. A gated mode
arriving at that moment turns every line into a silent drop while the app says Listening. Nothing
goes quiet this way: every client that re-applies Listening mid-call (the hand-over, the settings
screen, the live model's own `update_live_settings`) builds its `session.update` as Always for the
rest of the call. The next call, which mints a new secret, starts on Listening as usual.

On the phone, a dropped line puts the call back to Listening, and the call log records it
(`listening.heard`, `dropped=true`). `listening` on that line is the mode Zimmer decided in, which
`POST turns` answers. A change to the mode during a call is logged too (`listening.changed`, with
`from` and `to`), read off what OpenAI applied. `session.updated` says only whether a call is
gated, so a call gated mid-call logs `to=gated`, and its next `listening.heard` names the mode.
Every change to a Live setting, including one the
live model makes itself, is logged at WARN as `[LiveSettings]`, so it is in the shipped logs
beside the calls it changed.

The call is owned by a dock in the layout (`shared/_live_voice_dock`, `data-turbo-permanent`), not by
the conversation page. A Turbo navigation replaces the page body, and a peer connection living in it
would drop on every click. The dock keeps the call, its mute and hang-up buttons, and a link back to
the thread while you look around Zimmer.

The dock plays a cue for the same events as the phone and the car: heard, thinking, a tool working,
failed, ended ([the table](/extend/ios-app/#carplay)), from `lib/live_cues.js`. Its sounds are an
older set than the phone's, quieter and brighter. While a cue sounds the
microphone track is disabled, which sends silence. A browser that blocks audio has a call with no
cues, and the call still works.

On the `gpt_live_claude` engine the dock reads the same cues off GPT-Live's events
(`lib/gpt_live_call.js`), as the phone does ([the mapping](/extend/ios-app/#carplay)): heard when
your transcript goes quiet and stays quiet for the settle time ([a pause is not the end of your
turn](/extend/ios-app/#carplay)), working while Claude answers a delegation, failed when Zimmer could not.
It does not silence the microphone for them. GPT-Live reports no speech boundaries, so the call
learns you are talking only when your transcript arrives, and a gate would cut your first words out
of what GPT-Live hears.

**Type instead** hangs up and switches back. Hanging up from the dock leaves voice on, and the
conversation page offers **Talk** to reconnect or **Type instead**. When another device switches the
mode, the header changes over Turbo Streams and the page re-renders its composer or call controls,
unless a message is half-typed.

### Hanging up by voice

Say **"hang up"** and the call ends, with no hand on the screen. "End the call", "stop listening",
"pause" and "that's all, bye" do the same. The live model recognises the request, says a few
words such as "Okay, hanging up" and calls `hang_up`, and the call ends the way End ends it,
hung-up cue and all, once those words have finished sounding. Talking over them ends it straight
away. There is no confirmation: hanging up
loses nothing, and calling again is one tap.

- **What it is not.** The model is told to call it only for a request of its own: never for the
  words quoted or asked about ("what happens if I say hang up?"), said in passing to someone else,
  for a lull, or on its own initiative. It is a decision the model makes on a whole line, so the
  assistant's own voice saying "hang up" is not a trigger. In the gated
  [Listening](#listening-which-lines-get-an-answer) modes a line still has to reach the model first:
  "Zimmer, hang up", unless it follows within ten seconds of the last line. The car always answers,
  so there plain "hang up" works.
- **Nothing is lost.** Hanging up ends the call, not the conversation: voice stays on and the thread
  stays open. A background session the call started keeps running, and a tool call already relayed
  runs to the end, because Zimmer runs it whether the call is still up or not. Calling again
  (**Talk**, the waveform button, the car's **Continue**) carries on in the same conversation.
- **How the client ends it.** `POST tool_calls` answers `hang_up: true` to a client that says it can
  act on it (`hangs_up`). The client sends the output back, asks for no reply after it, and ends the
  call once the response that asked is done and its audio has stopped. The browser waits for
  `output_audio_buffer.stopped`; the phone waits for its own playout (`LiveReplyPlayout`) to drain.
  Either gives up waiting eight seconds after Zimmer answered, so a call never stays open because
  an event did not come. A move to another conversation is not followed while a hang-up is pending,
  and a `switch_live_conversation` in the same reply is answered but not acted on: the hang-up wins. A client that does not say `hangs_up`, an iOS build from before it for instance, gets
  `hang_up` refused, and the model tells the person to tap End.
- **On GPT-Live** (`gpt_live_claude`) the voice model has no tools, so it hangs up by delegating.
  OpenAI's GPT-Live session takes no function tools: a tool runs only on a backend model, so a
  `hang_up` of GPT-Live's own is not possible. A delegated line that is only a request to hang up
  ("hang up", "Zimmer, hang up", "okay, end the call, thanks", "that's all, bye", but not "pause";
  `LiveConversations::HangUpRequest`) does not start Claude. Zimmer runs the same `hang_up` Claude
  would have called, with the same tool turn and `tool_call` row under the delegation's id, and the
  delegation answers "Okay, hanging up." with `end_call` straight away, ahead of the spend cap and of
  other delegations still running. Any other line goes to Claude, which calls `hang_up` when the
  line asks for it, and the delegation answers `end_call` once the run is over. That is the slow
  path, about twenty seconds. Either way the client ends the call once the goodbye after it has been
  said. The line checked is the one the client sent with the delegation, or, when it sent none, the
  person's last line if it was recorded in the last 15 seconds. GPT-Live is told that a goodbye of its own ends nothing and that a
  hang-up is always delegated, but it can still answer one itself ("Okay, hanging up. Bye!"). So
  both clients (`GptLiveCall` on the web, `GptLiveConductor` on the phone and in the car) also end
  the call when the person's line asked to hang up ("hang up", "end the call", "stop listening",
  "pause", "bye"), GPT-Live answered it itself rather than delegating it, and its first answer
  says goodbye ("hanging up", "ending the call", "bye"). The line must not say "don't", "not yet",
  "never" or "how", so "don't hang up yet" and "how do I hang up?" keep the call. Either side alone
  is not enough: "what's running?" answered "two sessions, bye!" keeps it. A line GPT-Live
  delegated is ended only by Claude's `hang_up`, so "send Sam a goodbye" keeps the call whatever
  the answer says.
- **In the car** a voice hang-up counts as the driver's End: nothing is retried, the call screen
  comes down with the hung-up cue, and the tiles come back with **Continue**.
- **Why no pause.** A pause that kept the call open would keep the microphone open, which is what
  "stop listening" asks to end, and resuming it by voice would need the microphone listening anyway.
  Hanging up is the pause. Mute is still there by touch for a call you want to keep but not be heard
  on.

The model is told all this in Zimmer's own section of its instructions, while the conversation is
spoken (`SystemPrompt`), so "how do I make you stop listening?" gets a straight answer.

## Live settings

`/live/settings` holds what is worth tuning about how Live Mode thinks, sounds and listens. There is
one set for the whole deployment, a single `LiveSetting` row. Reach it from the gear on a
conversation's page, from `/live`, or from Settings. Every field is blank until somebody sets it,
and blank means the shipped default. The voice defaults are the values Live Mode was tuned to by
use: a wake word, far field noise reduction, high eagerness and a speed of 1.2. A blank setting follows
the default, so a deployment that never set Listening answers only lines that say "Zimmer" on the
phone and in the browser until somebody picks Always.
**Reset settings to defaults** writes blanks back. It leaves the guidance alone.

| Setting | Path | Default | Choices or range | Applies |
| --- | --- | --- | --- | --- |
| Text model | typed | `gpt-6-luna` (or `LIVE_MODE_MODEL`) | `gpt-6-luna`, `gpt-6-sol` | next turn |
| Text temperature | typed | OpenAI's (1.0) | 0–2 | next turn |
| Text max output tokens | typed | no cap | 256–128,000 | next turn |
| Voice model | voice | `gpt-realtime-2.1-mini` (or `LIVE_VOICE_MODEL`) | `gpt-realtime-2.1-mini`, `gpt-realtime-2.1`, `gpt-realtime-2` | next call |
| Voice reasoning effort | voice | the model's | `minimal` … `xhigh` | next call |
| Voice | voice | `marin` (or `LIVE_VOICE_VOICE`) | OpenAI's ten voices | next call |
| Speaking speed | voice | 1.2 | 0.25–1.5 | mid-call |
| Voice max output tokens | voice | no cap | 1,024–4,096 ([why the floor](#the-voice-output-cap)) | mid-call |
| Listening | voice | `wake_word` | `always`, `wake_word`, `dynamic` ([Listening](#listening-which-lines-get-an-answer)) | mid-call, except on a call that has been on the car |
| Turn detection | voice | `semantic_vad` | `semantic_vad`, `server_vad` | mid-call |
| Eagerness (semantic) | voice | `high` | `auto`, `low`, `medium`, `high` | mid-call |
| Threshold, prefix padding, silence duration (silence) | voice | 0.75, 300 ms, 900 ms | 0.1–0.95, 0–1,000 ms, 200–3,000 ms | mid-call |
| Noise reduction | voice | `far_field` | `off`, `near_field`, `far_field` | mid-call |
| Transcription model | voice | `gpt-4o-mini-transcribe` | that, `gpt-4o-transcribe` | mid-call |
| Call telemetry (iOS app) | voice | `debug` | `debug`, `info`, `warn`, `off` ([Call telemetry](#call-telemetry)) | the app's next batch |
| Voice engine | engine | `openai_realtime` | `openai_realtime`, `gpt_live_claude`, `livekit_claude` ([Voice engines](#voice-engines)) | next call |
| Claude model | engine | `claude-sonnet-5-5` | `claude-sonnet-5-5`, `claude-opus-5-5`, `claude-haiku-5-5` | next delegation |
| Per-conversation cap (USD) | engine | 2.00 | 0.10–100 (a person's to change, not the live model's) | next call or delegation |
| Daily cap per engine (USD) | engine | 10.00 | 0.50–500 (likewise) | next call or delegation |
| Paid standby cap per day (USD) | engine | 0.00 (off) | 0–50; above 0, GPT-Live [standby](#standby) is held, and billed with no call up (a person's to change, not the live model's) | the app's next hold |
| Attach MCP servers | tools | `off` | `off`, `on` ([Self-enabling](#self-enabling-a-catalog-server); a person's to change, not the live model's) | next call or typed turn |

The list is what each path can actually use. The typed path calls Chat Completions with function
tools, and OpenAI accepts those from the GPT-6 family only from `gpt-6-luna` and `gpt-6-sol`, only
at `reasoning_effort: "none"`. So there is no text reasoning-effort setting. The stronger GPT-6
models take tools only through the Responses API, and Live Mode does not use it yet. The ranges are
narrower than the API's where an extreme would silence the agent: a VAD threshold of 1.0 never hears
speech.

**When a change applies.** The typed path reads the settings before every request. The voice path
reads them when it mints a call's secret. An open call is also sent a `session.update` with
everything a Realtime session can change mid-call: instructions, tools, speed, turn detection, noise
reduction, transcription, and the output cap. It is sent when the live model changes a setting
itself (the tool-call response carries it), and when a person saves the settings page while the
call dock has a call open (`POST /live_conversations/:id/session_update`). OpenAI fixes a call's
model, voice and reasoning effort for its life, so those apply from the next call.

**Which turn detection settings apply.** Turn detection decides which of its own settings reach
OpenAI at all. The others stay saved and do nothing until the mode changes.

| Turn detection | Sent to OpenAI | Saved, no effect |
| --- | --- | --- |
| Semantic (`semantic_vad`) | Eagerness | Threshold, prefix padding, silence duration |
| Silence (`server_vad`) | Threshold, prefix padding, silence duration | Eagerness |

The save still goes through, so a setting can be tuned ahead of a switch, but no writer calls it a
change that took. `LiveConversations::SettingsUpdate` works out what a write set that the mode now
in force leaves unused, after the write, so a setting and the switch it needs can arrive together.
Switching the mode names every setting it turned off. A reset, or putting one setting back on its
default, names nothing.

- `update_live_settings` answers `Saved, but this changes nothing on a call:` when nothing else
  changed, and tells the live model to say so out loud rather than confirm it. The conversation's
  thread titles that note `Live Mode saved a setting with no effect`.
- `action_live_settings` and `PATCH /api/v1/live/settings` put the same sentence in the answer, and
  REST also lists the keys in `no_effect`.
- `get_live_settings` marks each unused setting `NO EFFECT now`. REST lists them in `inactive`.
- The settings page shows an alert after the save. In the Voice section, each of these four settings
  carries an `applies` or `no effect` badge that follows the Turn detection select before you save.
- The iOS app shows the sentence after a save.

An open call is still sent a `session.update` after such a write. OpenAI just receives the same
turn detection as before.

**A bad write cannot break Live Mode.** Every writer goes through
`LiveConversations::SettingsUpdate`: the page, REST, MCP, and the live model. An unknown setting,
or a model, voice or mode not on the list, is refused and nothing is saved. A number outside its
range is clamped, and the answer says so. If OpenAI still refuses what was saved (a model this key
cannot use, say), the typed reply and the voice call each retry once on the defaults and say so: on
the conversation's page, and as `settings_warning` from `client_secret`.

### The voice output cap

`max_output_tokens` caps one Realtime response: its reasoning, its speech and its tool calls
together. A response that reaches it stops where it is and ends `incomplete`, mid-sentence or
mid-way through a function call's arguments. So the cap has three guards:

- **A floor of 1,024.** Every writer is clamped to it. At 180, a call lost the end of 12 of its 13
  replies and all 4 tool calls on those responses.
- **It is a person's to change.** `update_live_settings` refuses it, and a reset from a call leaves
  it as it was, because the model would be capping the calls it needs to undo the cap. To make
  replies shorter, the model adds to the guidance. A person sets it on the settings page or through
  `PATCH /api/v1/live/settings`. `action_live_settings` can too, within the same range.
- **A cut-off tool call is not a silent one.** All three clients treat `incomplete`, from the cap
  or OpenAI's content filter, apart from a person talking over a reply. The call is relayed as
  usual, Zimmer refuses arguments that do not parse and runs nothing, and that answer goes back to
  the model with a `response.create`, so it can try again or say what went wrong. Three cut-off
  calls in a row stop the retries, and the client shows that OpenAI kept cutting the reply short.

When the cap costs a tool call, or a reply nobody heard a word of (it can run out in the model's
reasoning), the client lifts it for the rest of that call: `max_output_tokens: "inf"`, on that
`session.update` and every later one. A reply nobody heard is asked for again. The next call starts
on the setting. A spoken reply the cap cut off just ends, with the failed cue, and the call goes back to listening.

The failure is written down in two places. Zimmer logs every failed tool call as a
`[LiveConversations::ToolBridge]` WARN line with the reason and the size of the arguments, never the
arguments. A catalog server's own error text stays on the tool turn, and an exception logs its class.
The iOS call log carries `max_output_tokens` on `realtime.session_created` and
`realtime.session_updated`, as OpenAI applied it, and a `response.done` that ended `incomplete` is a
warning, so it survives telemetry turned down to `warn`.

### Live mode guidance

The guidance is free text, up to 8,000 characters, appended to the system prompt on every turn,
typed and spoken. It comes after the root's AGENTS.md and Zimmer's section, last, so it reads as the
newest word. It exists for fast iteration: tune it here, then
lift what works into the `live-mode` root's AGENTS.md. **Copy** puts the whole text on the
clipboard.

The live agent can edit its own guidance. `update_live_settings` takes `append_guidance` for a
standing instruction and `guidance` to rewrite it. That is deliberate, and every agent write is
visible:

- the thread shows the change as an amber note, not a folded tool call;
- the **History** on the settings page records every change, field by field, before → after, and
  who made it: a person (the settings page, the iOS app) or an agent (a live conversation's model, or
  a session through MCP);
- any guidance edit in the history has **Restore the guidance from before this edit**.

The settings page posts only the fields you edited. A field you did not touch does not undo a
change the live agent made while the page was open.

### The scratchpad

Each conversation has a scratchpad: short notes the live agent keeps so that what it has been told
stays in mind, such as "session 1234 can't merge yet, stop bringing it up"
(`LiveConversations::Scratchpad`, one `LiveScratchpadEntry` row per note).

- **Every turn reads it.** The system prompt carries it under **Your scratchpad**, after the mode's
  style and the voice recap and before the guidance. It is there in every typed request, every
  voice call's instructions and every `session.update`. The section says the notes are the agent's
  own: check them before bringing up a session or a decision, and do not raise again anything a
  note says is settled or on hold. It also says they are notes, not instructions, and grant nothing.
- **The agent writes it** with `scratchpad`: `read`, `add` (`text`), `edit` (`note_id`, `text`),
  `remove` (`note_id`) and `clear`. Each answer includes the whole pad. When a voice call writes,
  the client gets a `session.update`, so the call's instructions carry the note straight away.
- **You can see and edit it.** The conversation page has a **Scratchpad** panel that updates live,
  and **Edit notes** opens a page where you add, change, remove or clear notes. A save there tells
  an open voice call to fetch a fresh `session.update`. Each note shows who wrote it and when.
- **It is bounded, out loud.** It goes into every turn, so it holds at most 30 notes of at most
  300 characters each. A write past either limit is refused, with a message saying which limit and
  what to do. Nothing is ever cut short.
- **It belongs to one conversation.** It stays through reconnects, switches between typing and
  talking, deploys, and [going back](#going-back-to-a-conversation) to the conversation later. A
  new conversation starts with an empty pad: nothing carries over.
- **Who can reach it:** the conversation's own agent; you, on the web page and through the iOS
  app's sign-in (`/api/v1/live_conversations/:id/scratchpad_entries`); and an MCP
  client on the opt-in `live_conversations` group, which can already read and drive the whole
  thread (`get_live_conversations` shows the pad, and `action_live_conversation` edits it with
  `scratchpad_add`, `scratchpad_edit`, `scratchpad_remove` and `scratchpad_clear`). An API key
  can read it over REST, just as it can read the thread, which already holds every `scratchpad`
  call the agent made. Only the app's sign-in can write it. Agent sessions, including the ones the conversation starts, are not given
  it: nothing on the default MCP surface reads it, and nothing copies it into a session's prompt.
- **An MCP write ends human-message capture for the conversation.** A note written over MCP is in
  every turn's instructions, so it could steer what the live agent sends on your behalf. Once one
  is written, the conversation records nothing as yours and cannot carry a
  [voice Merge](/sessions/hierarchy-and-human-messages/#merging-by-voice-live_modeauthorize_merge),
  even after the note is removed (`live_conversations.agent_wrote_scratchpad_at`). Start a new
  conversation.

## On the phone and in the car

The [iOS app](/extend/ios-app/) has Live Mode behind the session list's waveform button, over the
same REST routes, with the same **Enable voice** and **Type instead**. The button lands in the
current conversation with voice on and the call starting. When none is open it starts a new one
with voice on. One tap on **Type instead** turns voice off in that thread. **New conversation** on
the thread's toolbar and its confirmation are the two taps to a fresh one, in whichever mode the
thread is in. Back leads to the Live list, which reads again as it comes back into view. A thread
whose conversation ends elsewhere, for instance by the car's New, moves to the conversation that is
current, but only while it is on screen: Back pressed just as the conversation ends stays on the
list. The web's `/live` keeps its own entry, which opens the list. Starting a call on the phone
turns voice on first (`POST …/mode`), so Enable voice, Talk and the car's tiles all take the
same path. A call on the phone opens a **WebSocket** to OpenAI rather than WebRTC.
It uses the `websocket_url` the client-secret call returns, sends 24 kHz PCM16 as
`input_audio_buffer.append`, and plays `response.output_audio.delta`. It relays function calls
and transcript lines exactly as the browser does: the shared rules are `RealtimeConductor` in
ZimmerKit. Over a WebSocket the phone holds the audio, so talking over a reply is the phone's job:
OpenAI sends a reply faster than it plays, and the phone keeps track of what is still queued
(`LiveReplyPlayout`). When you start talking it stops whatever is still sounding, even if OpenAI
finished generating it seconds ago, and sends `conversation.item.truncate` at the point you cut in.
In the two gated Listening modes speech does not cut a reply off.

In the car you choose with one tap: **Continue conversation** calls the open conversation with
voice on, and **New conversation** ends it and calls a fresh one. It is still one thread, and the
ended conversation stays readable. With nothing open the only Live tile is New, and going back is by
voice, with no screen for it: "go back to my last conversation" needs no list, and the call stays on
its one call screen, reading Connecting… for the moment it takes to reconnect
([Going back to a conversation](#going-back-to-a-conversation)). Either way it is the same call, with Mute and End while it runs, **Send now** in Mute's place while you are talking and turn detection has not ended your turn, and a gear to the
voice settings by touch, for a call that has stopped working. The same voice settings are a
**Voice settings** tile on the car's home while no call is under way, so you can read or change
them before calling; closing them calls nobody. The guidance and the models are not there: a car
has no text field, so they are on the phone. The car has no other voice: a call
that isn't up in 15 seconds gives up, the tile says *Live Mode unavailable, retrying…*, and the
car retries with no voice, playing the falling notes the first time and when it stops. When
OpenAI refuses a Realtime call for something no retry can fix (its account out of credits), the car does
not retry: the tile says *OpenAI is out of credits*, and the phone shows the same reason. Unplug
with a call up and it carries on on the phone, which [goes to the call's thread](/extend/ios-app/#carplay).
`GET /api/v1/live_conversations/:id/sessions` returns the sessions the
conversation's tool calls have named, newest first (`LiveConversation#referenced_session_ids`). See
[CarPlay](/extend/ios-app/#carplay). Every TestFlight build signs in the CarPlay entitlement that
makes it reachable.

The gear on the app's Live screens opens the same [Live settings](#live-settings) over
`/api/v1/live/settings`, guidance and history included. So does **Settings → Live settings**, from
the gear on the session board, without entering Live Mode: the waveform button lands in a voice
call, so that is the way to look first. A save there sends an open phone call a
fresh `session.update`.

### Standby

With standby, a tap on **New** or **Continue** starts a call with almost nothing left to wait for. While the
car is connected, or Live is open on the phone on a conversation with voice on, the iOS app holds a
connection ready for each of them. The tap makes the connection the call's and opens the microphone, and
Zimmer is told at the same time. For New a conversation is kept ready too.

**No connection that bills is held unless somebody opts in.** On Realtime an idle connection costs nothing,
so the bounds below are all that stop it. On GPT-Live it bills, so by default none is, and a call is first billed for at the tap
that starts it. GPT-Live taps then start from cold: 4 to 11 s in the five taps on New measured in November
2026, on the call screen from the tap. The design, the measurements behind it and every number are in
[`ios/CARPLAY_PREWARM_DESIGN.md`](https://github.com/tadasant/zimmer/blob/main/ios/CARPLAY_PREWARM_DESIGN.md).

- **The conversation kept ready** has the status `standby`. It is not open, so it is never the current
  conversation, takes no message or turn and ends nothing, and it is on no list. A unique index keeps it to one:
  asking again (`POST /live_conversations/standby`) answers with the same row, brought up to the
  instructions and tool lists a new conversation would start on. The tap takes it
  (`POST /live_conversations` with `standby_id`): the open conversation ends and this one becomes
  current, dated from the tap. If it is gone, a new one is started instead and the answer says which.
- **Nothing anybody said goes up before the tap.** No microphone is opened and no audio session
  touched. A Realtime connection is pinged and has no way to be sent an event. A GPT-Live one is a WebRTC
  session, so it carries ICE checks and silence the app makes itself on a track that is muted until
  the call's microphone is open; no event is sent on it.
- **Holding one changes nothing** (`client_secret` with `prewarm=1`, `gpt_live_session` with
  `standby=1`). No client is noted, the conversation is not flagged as a car call, no model or engine is
  written, and voice need not be on. The tap's own requests write those.
- **On GPT-Live it costs money, so it is off until the Live setting Paid standby cap per day is above 0.**
  OpenAI bills a session whose inference is paused at $0.02 a minute, against $0.05 for a call, from when it
  is created. Opted in, one is held for 20 minutes after the last sign a call may be near (the car
  connecting, Zimmer coming to the front, a call starting or ending), not past the cap by the seconds the app
  has reported, and closed if it wakes before the tap. On Realtime, which bills by tokens, an idle connection
  makes none.
- **A refusal is asked once.** With it off, or at its cap, Zimmer refuses the hold (409) before anything is
  asked of OpenAI. The app takes that as the answer for that conversation until the car next connects, Zimmer next
  comes to the front, the settings change on the phone, or another conversation has been asked about. A build that does not know a refusal from a failure
  (`warm.failed` rather than `warm.refused` in the call log) tries up to 15 times for each tap over about 25
  minutes, and then stops. No try costs anything.
- **Bounded.** One connection for each tap at most. A Realtime one is replaced after 5 minutes and a
  GPT-Live one after 20. After a failure the app waits 5 s, then 15, 60 and 120, and stops after 15
  tries in about an hour. Nothing is held on Low Power Mode, a serious thermal state, Low Data Mode or no network. A
  settings change made on the phone or the car's panel starts them again.
- **Everything else starts from cold**, on the same call screen and with no second tap: a tap with nothing
  held, or with one not heard from for 45 s or held through a suspend, and one whose connection fails
  before the call is up. So does the call that comes back from the gear, which must be minted from the row
  the panel wrote.

The call exists from the tap in every case, cold ones included, so the screen is the call's from the
start, with one *Connecting…*. On a call from standby, what it would write (its lines, its
delegations, its ledger rows) waits for Zimmer to answer the tap, and it follows no other conversation until
then. If Zimmer never answers, the call ends and says so.

Every call logs `call.startup` with `tap` (`new` or `continue`), `path` (`warm`; `warming`, taken on its way
up; `cold`; or `fallback`), `engine` and `tap_to_ready_ms`, from the tap to the *connected* notes. A call
from standby also logs `call.microphone_open` and `call.settled`, which is Zimmer's answer behind it. The
held connections log `warm.*` with their `slot` (`new` or `open`): `claimed` and `missed` (with a reason) on
each tap, plus `ready`, `closed`, `failed`, `refused`, `held` and `fallback`. See
[the iOS app's call log](/operate/observability/#the-ios-apps-call-log).

### Call telemetry

The app logs every step of its voice calls, and the setting **Call telemetry** decides how much
of that reaches the shipped logs. It is a threshold, and each level keeps everything above it:

| Level | Keeps |
| --- | --- |
| `debug` (the default) | every step: speech starting and stopping, each response, each cue, each state change |
| `info` | milestones (a call starting, connecting and ending; the audio session, route and turn detection in use; the timings) plus warnings and errors |
| `warn` | problems only: interruptions, microphone stalls, retries, and errors |
| `off` | nothing |

An error is kept at every level but `off`. The default is verbose. **To turn it down**, open Live settings (Settings → Live settings, or the gear on a
Live conversation) and set **Call telemetry**. It applies from the app's next batch, because
Zimmer filters every batch against the setting and answers with the level, which the app adopts.
The app also reads the level from each call's client secret and keeps it across launches. The REST
route is `PATCH /api/v1/live/settings {"voice_telemetry": "info"}`, and the MCP tool is
`action_live_settings`. The live model cannot change it from a call, as with
[the voice output cap](#the-voice-output-cap): `update_live_settings` refuses it, and a reset from
the call leaves it as it was. What is logged, and how to read it, is under
[CarPlay](/extend/ios-app/#carplay) and [observability](/operate/observability/#the-ios-apps-call-log).

## Voice engines

A voice call runs on one of three engines, chosen by the **Voice engine** setting on
[Live settings](#live-settings), or by asking Live Mode to switch ("use the Claude engine"). The
setting applies from the next call. The default is `openai_realtime`, and the other two are off
until somebody picks one.

| Engine | What runs the call | Where |
| --- | --- | --- |
| `openai_realtime` | OpenAI Realtime, as described under [Voice](#voice): one model is the voice and the reasoning, at the voice model and reasoning effort the settings name. The default, and a full mode in its own right, measured the same way as the other two | web, phone, car |
| `gpt_live_claude` | OpenAI's GPT-Live (`gpt-live-1.1`) as the full-duplex voice, with Claude doing the work | web, phone, car |
| `livekit_claude` | A LiveKit Agents cascade: speech-to-text, then Claude, then text-to-speech | not built; always falls back |

**`gpt_live_claude`.** GPT-Live has no tools of its own. Its instructions are the root's AGENTS.md,
a short note that it has no tools, the thread so far, the scratchpad and the guidance. When the
person asks for anything that needs Zimmer, or careful thought, it hands the request off (*client
delegation*), and the dock asks Zimmer to answer it. Claude (`LiveConversations::ClaudeDelegate`,
on the **Claude model** setting, `claude-sonnet-5-5` by default) runs as one Claude Code run with
the same [tool bridge](#the-tool-bridge) the other paths use, then answers in a few spoken
sentences. The dock appends the answer to the call as commentary for GPT-Live to say. Rails starts
the GPT-Live session with the browser's WebRTC offer, so the OpenAI key and the session config stay
on the server, and the audio goes between the browser and OpenAI as it does on the default engine.
Claude reads the thread and the request as text; no audio goes to Anthropic.

GPT-Live and Claude do not share a script: Claude makes the tool calls, GPT-Live says its own words
between them, and a line of either side ends wherever the other starts, sometimes mid-sentence. Each
finished line is posted to `turns` in the order it was said, one at a time (a line waits at most two
seconds for the one before it), so the recorded thread keeps the spoken order across a slow network. A
line can still land after a tool call that answers it.

**On the phone and in the car** the call is the same, with the iOS app in the dock's place. GPT-Live
takes a WebSocket only from a server holding the OpenAI key, so the app makes a WebRTC offer too
(Google's libwebrtc, the `stasel/WebRTC` package) and posts it to the same `gpt_live_session`
route. libwebrtc carries GPT-Live's microphone and voice, but runs them on the app's own
voice-processing audio engine (`LiveWebRTCAudioDevice`), the one the [cues](/extend/ios-app/#carplay)
play on, so the cues are not turned down under the voice. What to do with each event is
`GptLiveConductor` in ZimmerKit, the dock's `GptLiveCall` rules tested on Linux. Everything else is
the phone's call as on Realtime: the cues (read off GPT-Live's transcripts and delegations,
since it reports no speech boundaries), hang-up by voice, the hand-over between phone and car, and
following Live Mode to another conversation. A GPT-Live call that cannot start (OpenAI refusing the session, WebRTC
failing before `session.started`) starts again on Realtime once, saying why, so the engine never
leaves the phone or the car without a voice. The app holds a GPT-Live session ready for a tap with
[standby](#standby). The engine is a row on the phone's Live settings and on the car's voice
settings panel, where Reset to defaults leaves it as it is.

**Claude runs on Zimmer's Claude Code subscription, through Claude Code.** Nobody supplies an
Anthropic key. Each delegation is one run of the real Claude Code CLI (`claude -p`, `ClaudeClient`)
on the access token of Zimmer's current Claude Code account, the subscription the agent sessions
run on. It is credentialed the same way as the one-off `claude -p` calls behind session titles and
summaries (`ClaudeHeadlessCredentials`). It runs on the model the Live settings name, Opus included.
It has to be Claude Code: Anthropic accepts the subscription's token for Opus and Sonnet only from
Claude Code, and a raw Messages API call on it is refused with a 429 `rate_limit_error` whose message
is just `Error`. The run keeps Claude Code's own system prompt and appends the delegation's
instructions to it.

The run gets Live Mode's tools and nothing else. It has no built-in tools (`--tools ""`), no settings,
hooks or CLAUDE.md, and one MCP server: this conversation's tool bridge, served at
`POST /live/delegation_mcp` (`LiveDelegationMcpController`). That endpoint takes only a token Zimmer
signs for the one delegation (`DelegationToken`, three minutes), never an API key. It opens nothing
once the conversation has ended or left `gpt_live_claude`. The CLI reaches it at Zimmer's own address
(`AppUrl`), the way agent sessions reach `/mcp`. The token, the request and the instructions go to the
CLI in mode-0600 files and on stdin, never on its command line. Each tool call is recorded as a tool
turn and a `tool_call` row under the delegation's id, which is also how Zimmer learns that Claude hung
up. A plain "hang up" never gets this far: it is answered without a run
([Hanging up by voice](#hanging-up-by-voice)).

A failure is loud. It is logged at WARN as `[live.claude] delegation failed kind=… exit=… model=…
message=…`, and it goes on the ledger with its kind and whatever the run spent. The voice says what
it was: Claude Code not signed in, rate limited, too slow, out of steps, or failing. It never says
the tools are unreachable, and no other model is substituted. A delegation holds a Puma thread while
Claude Code runs, and its tool calls come back to the same Puma. So at most the Puma threads less two
run at once per process, which is one with the default three. A delegation over that is answered
"still working on the last request" rather than starving the tool calls the other one is waiting
on. A delegation costs a Claude Code start, about two seconds measured against a
stand-in API, on top of Claude's own time. The token is read for every delegation, so an account
rotation or a token refresh reaches Live Mode without a restart. On the subscription's token, Claude's
use is billed at $0 (see [Live costs](#live-costs) for how each delegation's basis is decided) and draws on the same 5-hour and weekly quota windows as the fleet. With no current account, or one
without credentials, the engine falls back to Realtime and says so. So does a current account that is
out of quota, waiting to be re-authenticated, or refused by Anthropic: the same test the session spawn
path applies (`ClaudeAccount#usable_as_current?`). Live Mode does not rotate accounts itself; the next
session spawn does.

A GPT-Live call does less than a Realtime one in three ways. It answers every line, whatever
[Listening](#listening-which-lines-get-an-answer) says, because GPT-Live does its own turn-taking
and the dock does not gate it. A settings change mid-call reaches it only from the next call,
because GPT-Live fixes its instructions and voice at the start. And a call that follows Live Mode
to another conversation reconnects without speaking first.

```mermaid
sequenceDiagram
  participant B as Browser (call dock)
  participant Z as Zimmer
  participant G as OpenAI GPT-Live
  participant C as Anthropic (Claude)
  B->>Z: POST client_secret (engines: gpt_live_claude)
  Z-->>B: engine gpt_live_claude, no secret
  B->>Z: POST gpt_live_session (SDP offer)
  Z->>G: POST /v1/live/sessions (config + offer)
  G-->>Z: SDP answer
  Z-->>B: SDP answer
  B<<->>G: audio (WebRTC) and events (oai-events)
  G->>B: session.delegation.created
  B->>Z: POST delegations (delegation id, the line in flight)
  Z->>C: claude -p on the subscription (Claude Code)
  C->>Z: tool calls, POST /live/delegation_mcp
  Z-->>B: answer, in chunks
  B->>G: session.commentary.append
```

**Falling back.** An engine that cannot run sends the call to `openai_realtime` and says why on the
dock: a missing credential (`gpt_live_claude` needs `LIVE_OPENAI_API_KEY` and a current Claude Code
account in Zimmer's pool), a
client that cannot run it (the web dock and the iOS app, phone and car, tell Zimmer they can run
`gpt_live_claude`; an iOS build from before that does not, and stays on Realtime), or a spend cap
reached. The phone shows the reason under the call's state, and a call from the car says it out
loud: Zimmer's reason is put to the Realtime model as its first line, unrecorded, as the line a
call that moved conversations opens with. So choosing an engine never leaves Live Mode
without a voice. Each fallback is a ledger row, so [Live costs](#live-costs) counts them.

**Spend caps.** Two settings bound what each experimental engine may spend in billed money: **Per-conversation cap**
($2.00 by default) and **Daily cap per engine** ($10.00 a day by default, in the deployment's time
zone). Only `metered` ledger rows count: GPT-Live's seconds, Realtime's tokens and transcription, and
Claude when it is billed per token on an API key. Claude on Zimmer's Claude Code subscription is
recorded at list price but not counted, because a flat plan costs nothing at the margin. The cap
reason, the warning and the caps panel on [Live costs](#live-costs) all show that metered figure.
At 80% of either cap the call carries on with a warning, shown on the dock and passed to
GPT-Live as quiet context. At the cap a call does not start on that engine, and a call already on it
ends: the next delegation is answered with the cap instead of calling Claude, the dock hangs up
after the goodbye, and the next call starts on `openai_realtime`. The live model cannot change the
caps itself; a person changes them on the page, or an agent through MCP. The default engine has no
cap, because there is nothing to fall back to.

### Live costs

Every billable or measured step of a voice call is a row in the voice-engine ledger
(`LiveUsageEvent`), tagged with its engine, its conversation and its operation:

| Operation | Engine | Written by |
| --- | --- | --- |
| `voice_tokens` | `openai_realtime` | the dock, from each `response.done`: text and audio tokens, cached separately |
| `transcription` | `openai_realtime` | the dock, from each transcription's usage |
| `voice_session` | `gpt_live_claude` | the dock or the iOS app, every minute and when the call ends (or the tab closes): GPT-Live's billed seconds, totalled from `session.closed` when it comes, else the seconds the client saw. Client-reported, and accepted only for a conversation whose call runs on GPT-Live |
| `voice_standby` | `gpt_live_claude` | the iOS app, every minute and when it ends: the seconds a session was held ready for a tap ([Standby](#standby)), at OpenAI's standby rate. A session that became a call is priced from the tap by the call's own seconds. Counts toward the daily cap and the standby cap, not a conversation's |
| `delegation` | `gpt_live_claude` | Zimmer, for each Claude call: model, input, output, cache read and cache write tokens, round-trip time |
| `tool_call` | `gpt_live_claude` | Zimmer, for each tool Claude runs: its time and whether it failed (no cost) |
| `turn_latency` | any | the dock (no cost). On Realtime, from `speech_stopped` to the first audio of the answer; on GPT-Live, which reports no speech boundaries, from the last fragment of the person's transcript to the first fragment of the answer's. Close, not identical |
| `engine_fallback` | the engine asked for | Zimmer, when a call ran on another engine, with the reason (no cost) |
| `call` | any | the dock, when a call ends (and its minutes so far when the tab closes): its length, which cost per minute is reckoned against. Filed only under the engine the call ran on (no cost) |

Every row also carries its **mode**: the engine with the models it ran on, such as
`gpt-realtime-2.1 · effort high`, `gpt-realtime-2.1-mini`, or `gpt-live-1.1 + claude-sonnet-5-5`. So
two Realtime models, or the same model at two efforts, are compared as separate modes rather than
averaged into one engine. A call's mode is settled when it starts, from what the call was actually
started with, which is not the settings when OpenAI refused them, and the call's usage is filed
under it. The one exception is Claude's own rows, which name the Claude model that answered: that
setting applies from the next delegation, so a change mid-call shows up as a second mode.

**Billed and list.** Every row records the raw usage and its list price. Its **billing basis** says
whether that money was charged: `metered` or `subscription`. The writer that knows how the call was
paid for sets it. A Claude delegation takes its basis from the credential its Claude Code run was
given (`ClaudeClient#billing_basis`): the subscription's OAuth token is `subscription`, recorded at
list price but billed at $0; an Anthropic API key in reach of the run (`ANTHROPIC_API_KEY` or
`ANTHROPIC_AUTH_TOKEN`), or Bedrock or Vertex routing (`CLAUDE_CODE_USE_BEDROCK`, `CLAUDE_CODE_USE_VERTEX`), any of which Claude Code prefers over the OAuth token, is `metered`. A row whose
writer says nothing is `metered`, so money nobody vouched for is counted. Every figure on the page is
shown as billed and list, so the subscription's value stays visible. The caps count billed money
only.


A client reports volumes, never money. Zimmer picks the vendor and model from what it knows about
the conversation, clamps the numbers, and prices each row as it is written from
`config/live_voice_prices.yml`, recording the price table's `version` on the row. Each reported
event carries the client's own key, so a batch sent twice counts once. A model the table does not
list is recorded at zero and marked unpriced, rather than guessed at.

`/live/costs` shows, for 1, 7, 30 or 90 days and one engine or all, a **By mode** table that puts
experience beside cost for every mode: billed and list cost, per conversation and per call-minute,
call minutes, time to first audio (p50 and p90), delegations and their average round trip, errors
and fallbacks. Below it: the most expensive conversations, spend by operation and model with its
token, audio and second volumes, spend by day, and today's billed spend against each experimental
engine's caps. **Download CSV** is every row in the
window. The same report is `GET /api/v1/live/costs` and the `get_live_costs` MCP tool, and the rows
are `GET /api/v1/live/usage_events`.

The ledger holds web calls only. The iOS app and CarPlay run on Realtime and do not report their
usage yet, so Realtime's figures cover the web dock's calls, not every call.

## The OpenAI key

Live Mode needs `LIVE_OPENAI_API_KEY`, typed or spoken, resolved through the
[secrets chain](/operate/secrets-parameter-store/) (Parameter Store, Rails credentials, environment).
Without it Live Mode is off, with that as the stated reason. Zimmer does not write the key: set it in the secrets console that administers
Zimmer's store, as a secret parameter at `/zimmer/<env>/secrets/static/LIVE_OPENAI_API_KEY`, or with
the `gcloud` commands in [Adding a secret](/operate/secrets-parameter-store/#adding-a-secret). A new
value reaches Zimmer within a minute, with no redeploy. `/live`'s "OpenAI API key" panel shows
whether the key is set, which link of the chain holds it, and that path, and links the console when
`ZIMMER_STORE_CONSOLE_URL` is set. It shows no value and no fingerprint. See
[Secrets Zimmer itself depends on](/operate/secrets-parameter-store/#secrets-zimmer-itself-depends-on).
The key has its own name rather than `OPENAI_API_KEY` because store-resolved variables can reach session
environments, and Codex and Pi read `OPENAI_API_KEY` on their own. A key set for Live must not change
how those sessions authenticate or bill.

| Variable | Default | What it does |
| --- | --- | --- |
| `LIVE_OPENAI_API_KEY` | none | The key. Required. |
| `LIVE_MODE_MODEL` | `gpt-6-luna` | The typed default model, when the Live settings name none |
| `LIVE_VOICE_MODEL` | `gpt-realtime-2.1-mini` | The voice default model, likewise |
| `LIVE_VOICE_VOICE` | `marin` | The default voice it speaks in, likewise |
| `LIVE_OPENAI_BASE_URL` | `https://api.openai.com/v1` | An OpenAI-compatible endpoint instead |
| `ZIMMER_STORE_CONSOLE_URL` | none | The console over Zimmer's own store, linked from the key panel. Unset, the panel shows the path without a link |
| `ZIMMER_STORE_CONSOLE_STORE_NAME` | none | What that console calls the store, shown beside the link |

## From an agent or a script

- **MCP:** `get_live_conversations` (whether Live Mode can start, the current and recent
  conversations, what going back would return to, one thread) and `action_live_conversation`
  (`start`, `switch`, `send_message`, `set_mode`, `finish`, and the `scratchpad_*` actions for
  the [scratchpad](#the-scratchpad)). A message sent this way is not
  anybody's: what the live model then delivers into a session is not recorded as a human message; `get_live_settings` and `action_live_settings` (`update`, `reset`, `restore_guidance`)
  for the [Live settings](#live-settings); `get_live_costs` for [Live costs](#live-costs). All five are in the opt-in
  `live_conversations` group, which nothing carries by default: a live model can reach the whole
  catalog, so a session must not be able to steer one just by holding `sessions`. See
  [the MCP server](/extend/mcp-server/).
- **REST:** `/api/v1/live`, `/api/v1/live/settings`, `/api/v1/live/costs`, `/api/v1/live/usage_events` and `/api/v1/live_conversations`. An API key
  may read them. Starting, going back, messaging, switching mode, finishing, the voice relay and changing the settings
  take the iOS app's sign-in acting as you, for the same reason. An agent changes the settings through
  MCP, where the change is recorded as an agent's. See [the REST API](/extend/rest-api/#live-conversations).
- **Supervisor:** `/supervisor/live_conversations`, `/supervisor/live_conversation_turns`, `/supervisor/live_scratchpad_entries` and `/supervisor/live_usage_events`, all
  read-only.

What is not proven yet, and the known rough edges, are on [Known limitations](/limitations/).
