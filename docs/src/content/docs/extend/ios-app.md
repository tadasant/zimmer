---
title: The iOS app
description: Zimmer on an iPhone — the session list, signing in through Zimmer's own OAuth server and through the edge's access proxy, how it is built and shipped to TestFlight, and what has not been proven on a device yet.
sidebar:
  order: 7
---

Zimmer's iOS app puts the sessions that need you on your phone. It lives in
[`ios/`](https://github.com/tadasant/zimmer/tree/main/ios) in this repo. It is set up the same way as
the Motet iOS app (`tadasant/motet`, `ios/`): a checked-in Xcode project, a Swift package whose
logic is tested on Linux, every check a script under `ios/bin/`, and a TestFlight upload on every
merge. [`ios/README.md`](https://github.com/tadasant/zimmer/blob/main/ios/README.md) is the
engineering design doc. This page covers what the app does and how it reaches Zimmer.

:::caution[Not yet proven on a phone]
The app host and its Access application are being added in the private companion repo. Until that
is applied and this route is deployed, nothing has run the two sign-ins end to end on a device. See
[Known limitations](/limitations/#the-ios-apps-two-sign-ins-have-not-run-end-to-end).
:::

## What it does

The app follows the web UI's board and session page: the same words, the same status colours
(needs input blue, running green, waiting purple, failed orange, trashed gray), the same actions.
Where the web UI has a button, the app has a swipe, a long press, or a menu item.

It looks like the web UI, too. The colours are the web UI's: a gray-50 page, white cards with
hairline borders, indigo as the one accent, and the web's pastel status badges. The web UI has no
dark mode, so the app's dark mode is built on the PWA's navy (the manifest's `#000e2b` and
`#031942`, the same navy as the otter mark). The gold of the mark shows up in a few small places:
the sign-in screen, empty states, the status summary's edge. Every token is in one file,
`ios/App/Zimmer/Support/Theme.swift`. It is laid out the way the Motet app's design layer is.

- **Lists sessions** in one of the web UI's five board views, from the view menu: *Your board*
  (the default — see below), *Last Changed*, *Last Touched*, *Created*, and *Ranked* (priority above spot, then
  precedence, then oldest first, as *Priority* and *Spot queue* sections). The view you pick is
  remembered; until you pick one, the app opens on Your board, and so does a choice an older build
  remembered as `user`, the board the dashboard drew before Your board was your categories. The
  server orders each view (`GET /api/v1/sessions?view=`), so the app shows the same sessions the
  web board does: the first 500 by Last Changed, Last Touched or Created, or the top 500 of Your board and
  Ranked; when more match, the list says so. In Ranked, *Reorder Spot Queue* (view menu) puts drag
  handles on the spot queue. A drop tells the server the nearest spot rows it landed between, as the web UI's drag-and-drop does, and the list is read again: a row
  dropped among the priority rows settles back into the spot block, since precedence cannot lift
  it out. A row let go in its own place asks the server for nothing, so its precedence stays as it
  was. Priority rows do not drag: the server places a drop by its spot neighbours only, so a
  priority row would lose its precedence. *Start Now*
  (press and hold a waiting session, or its session menu) takes its next turn now.
- **[Your board](/sessions/board-v2/)** (`?view=board_v2`) draws the flat views' compact rows under your own
  categories: *Uncategorized* first, then each category in your order, most recently changed first
  inside each (the agent's or Zimmer's last change, which opening a session does not move). Tap a category's header to collapse or expand it (stored on the category, so the web
  tab agrees). Press and hold a row for **Move to Category** — the same write as the web tab's drag
  (`PATCH /api/v1/sessions/:id/board_category`); the row moves at the tap and moves back if the
  server refuses. Snoozed and backlogged categories sit at the foot with their session counts and a
  **Wake** button. A search draws its hits flat, most recently changed first, so a hit in a
  collapsed or tucked-away category is never hidden. Creating, renaming, deleting, reordering, snoozing and backlogging categories are
  on the web tab and MCP.
- **Filters** as the web UI's filter form does, every filter combining with every other. The
  chips are one-tap presets: *Needs input* (the default), *Active* (everything not archived),
  *Waiting*, *Running*, *Failed* and *Archived*. The *Filters* button opens the whole form: any
  number of statuses, a scheduling class (*Priority* or *Spot*), an agent root and a genesis from
  the catalog, a [CarPlay fit](/sessions/carplay-fit/) (*Not laptop-only*, the driving default,
  *CarPlay-ok*, *Laptop only* or *Untagged*; *Any* by default), board visibility, and the web UI's quick filters (*All*, *All unarchived*, *All
  priority, unarchived*). A combination the chips cannot show is spelled out under them with a
  *Reset*. The form keeps your place and your choices while the board updates behind it. Filters and board visibility are remembered across launches, as the web UI remembers
  them in a cookie. Over the default filters *Ranked* shows waiting, running, needs-input and failed
  together, worked out each time as the web does, so leaving Ranked is back to *Needs input*. With no status ticked the list is every status but Archived, where the web reads ticking
  nothing as everything. Board visibility is *On board* by default, like the web UI's board, with
  *Snoozed & hidden*, *Backlogged* and *All* in the view menu and the form; a row's menu and the session menu offer *Move to backlog* beside *Hide*. Pull to refresh. Rows sit on one surface with hairlines between them,
  as the web board's Ranked rows do: the title on up to two lines, then one line
  with the status pill, a *Priority* tag, `#id`, a compact age ("41m", "3h"), the latest PR with
  its CI dot and a notes marker; then the web rows' facts on one quiet line — the agent root
  (the card's and `_ranked_row`'s), the genesis (the card's `genesis · class` pill; the class is
  the *Priority* tag above), the precedence as "rank 50" (Ranked's rank; "rank", since `#` is the
  id) and a heart when the heartbeat is on (the
  card's top-right heart), all off `session_json`; and a snoozed or hidden
  one adds when the snooze ends. A trashed session reads in the quieter ink and says when its restore window
  closes ("Expires Oct 16", from `trash_after`; "Deletion pending" once that date has passed), as
  the web page's "Expires 3 days from now" does, as a date. What is deleted then is what was held
  for a restore — the preserved clone, the scratch directory, prompt attachments — not the session. Ranked and search read the
  agent root from `include=board_row` where the session's own metadata has none. The board's rows
  do not carry the status summary: as on the web board, "where things stand" is on the session's
  page.
  Press and hold a row for the card's actions; *View PR* lists every PR the session opened, as
  the session menu does, where the row's line has room for the newest alone. On Ranked the long
  press also has the web row's ⋮ items *Promote to Priority* (which starts a waiting session; a
  promotion that could not start it says why) and *Demote to Spot* (to the head of the spot
  queue, `PATCH /api/v1/sessions/:id` with `place: top_of_spot`), and on Last Touched and
  Created, the views the web draws as cards, the card's heart: *Turn Heartbeat On* / *Off*
  (`PATCH /api/v1/sessions/:id/heartbeat`); the interval is set from the session's page.
- **Selects several to trash** (*Select Sessions* in the view menu). A session mid-turn goes, ending
  the turn, as in the web UI's bulk Trash (`end_turn`); one with queued messages is refused with the
  server's reason and stays; the rest go.
- **Refresh All**, after a confirmation, through `POST /api/v1/sessions/refresh_all`: re-reads
  transcripts, restarts failed sessions, and continues sessions waiting on you that you did not
  pause, up to 50 of those together. A session waiting on an approval stays where it is.
- **Searches** titles and metadata from the search box, or transcripts too with the
  *Transcripts* scope (the web UI's "Search transcript contents"; the first page of one bounded
  scan, and the list says so when the scan stopped before reading every session).
- **Acts on a row.** Swipe right to star or unstar. Swipe left to trash (or restore, in Archived)
  and to snooze (*Later today*, *Tomorrow*, *In 3 days*, *This weekend*, *Next week*, the web UI's
  presets, worked out in the phone's time zone; or *Custom…*, a date and time of your own from
  the next whole minute on, the web menu's picker) or hide. Press and hold for the rest: pause,
  restart, rename, *Refresh Transcript* (not on a running session, which is live already, as the
  web card hides its refresh), view the PR, open the session in the browser.
- **Asks before a restart that takes a session over.** Restarting a failed session goes at once.
  Restarting one waiting on you takes it over, so the app asks first in the web UI's words for
  what the restart will do: send an automated "continue" into its conversation, re-send a prompt
  its turn never delivered, or start over when its setup never finished. The server does not send
  its answer, so the app works it out from the fields it is made from (`session_id`,
  `metadata.clone_path`, `metadata.failure_reason`, `prompt`). The server's "never ran" is a blank
  `session_id` and no stored transcript, which the API does not say; a session whose runtime id was
  released as stale keeps its transcript with a blank id. So the session page counts the
  conversation it read, and the board, which cannot tell, never says the setup never finished
  from a blank id alone.
- **Opens a session**, laid out the way the web UI's phone page is: the title, then one line of
  chips (status, priority class, the agent root, `#id` and age, each PR coloured by state with its
  CI dot, board visibility) and one line of what runs it (runtime, model, effort). The root
  sits beside the status, so which root a session runs under reads without opening anything. Once
  that chip has scrolled up out of sight (reading the end of a long transcript, say), the root
  appears in small grey type under the `#id` title in the navigation bar, and goes again when the
  header is back, so it is never shown twice. The full-screen transcript, which has no header,
  always carries it there. Then *Where
  things stand* with how fresh it is ("as of 12m · 2 new since", the web's "messages since summary
  generated"), *Regenerate*, and *Newest message*, which scrolls to the end of the transcript. The
  page opens here, on the summary, not on the transcript. A session with no summary yet says so in
  the same card, and why: one is written when a running session stops, a session at rest can
  *Generate* one, and the last attempt's failure is shown when there was one. *Newest message* is
  in the same place. The summary is drawn by the transcript's markdown renderer, as
  the web's Status panel draws it, so its links open on a tap and offer Copy Link on a long press
  (a [link to a message does not scroll to it](/limitations/#a-link-to-a-transcript-message-in-the-ios-app-does-not-scroll-to-it)); for a failed session, why it failed (`metadata.failure_reason`,
  the exception and exit status, the web's failure details); then one divided card: the **Goal
  check** (the web panel's verdict and one line per criterion, when the goal is a catalog goal
  with checks; its tally names the goal, and a router that recorded no PR of its own says whose
  PRs were judged, "Judged on PRs recorded by #1044, which this session spawned", each session a
  tap away), the **goal** (a catalog goal by its name from `GET /api/v1/configs`, whether the
  session stores its id or its words, with its words under it; your own words as they are, where
  the web page says "Custom" and keeps the words for a hover), the notes (two lines each until
  tapped), the **MCP servers** (always there, as the web page's line is: a chip per server the
  session has wired, `all_mcp_servers`, green, red or grey for connected, failed or pending from
  `custom_metadata.mcp_servers_status`, the injected ones dashed and one a plugin brought, in
  `all_mcp_servers` but neither chosen nor injected, in italics as the plugin's; a failed
  server's error is a tap away; with none, the agent root's defaults marked *agent root default*,
  or *None*; *Edit*, or *Add* when there are none, opens the checklist), the **skills, hooks and
  plugins** (a line each, the same way: the chosen ids, or the root's defaults, or *None*, and
  *Edit* or *Add*),
  the **hierarchy** (who spawned it and what it spawned, each a tap away; folded when wider than
  four sessions; the closed row names the origin, and each row its agent root, its genesis and
  class, "this session", "origin", and "drawn under #id" where the session above did not spawn
  it, with the server's truncation reason when the walk was cut) and the **Human messages**
  (folded; the closed row has both counts, "1 message in this session · 1 elsewhere in the
  hierarchy", or "none recorded anywhere in this hierarchy" and what that search could not
  cover; inside, each channel capture is not configured for, as the web panel's amber notice,
  then who said what, through which channel, tagged *this session* or *elsewhere*, an elsewhere
  message with the session it was said in a tap away). *Modify Goal* (in the menu or the goal's
  *Edit*) is the web page's goal picker: the catalog's goals by name with their words, stored as
  their words as the web picker stores them, your own words, or none. Two things the web panels
  show are not on the phone, because the API carries neither: a Slack message's *view in Slack*
  link, and *which* plugin brought an MCP server (the app marks the server as a plugin's without
  naming it), and the skills and hooks a session's plugins bring (the web lists them read-only;
  the app's line says only that its plugins may bring some). The
  conversation follows, newest last, each message with its age, rendered the way the web renders
  it: headings, paragraphs, lists that nest, quotes, tables and rules drawn as blocks, with
  emphasis, code spans and links inside them, and bare URLs made links as the web's autolink
  makes them. A link opens on a tap. A link to one of this Zimmer's own pages, on either of the
  origins the app signed in to, opens the app's screen for it instead of the browser: a session
  (`/sessions/<id>`, or its slug, which the app looks up) is pushed over the page the link was on,
  so Back returns to it, and the board, a new session, the inbox, triggers and a trigger, token spend (`/token-spend`, or the older
  `/costs?session_id=`), health, CLIs, settings, API keys and Live each open their tab or sheet. A page the app has no
  screen for [opens the browser](/limitations/#a-zimmer-page-the-ios-app-has-no-screen-for-opens-the-browser),
  as does every other site's link; *Open in browser* on a session or trigger still opens the web page. A long press on a paragraph or list item that holds
  links opens a menu with *Open Link*, *Copy Link* and *Share…* for each of them, and *Copy Text*,
  so a long signed URL in an agent's message can be pasted elsewhere; a paragraph with links is
  copied through that menu rather than selected. A link in a heading or a table cell opens on a
  tap, and its block's menu has no link entries.
  A long press on any one block of a message copies that block alone: *Copy Paragraph* (*Copy
  Text* on a paragraph with links), *Copy Heading*, *Copy Code* (without its fences), *Copy Quote*
  (without its `>`s), *Copy Table* (cells a tab apart), and on a list item, *Copy Item* and *Copy
  List*. That is how a reply an agent drafted in a quote or a code block goes to the clipboard on
  its own. The words are copied as they read, without the markdown around them, and a block
  inside a quote or a list item is copied with it. In the conversation the same menu also has
  *Copy Whole Message* and, on a message that can be forked, *Fork from Here*; the status summary
  and a message still sending offer the block's copy alone. It reads markdown as the web's GFM renderer does: `#1293` at
  the start of a line stays text rather than becoming a heading, and a table or list may follow
  a paragraph's line without a blank line between. Fenced code is in the monospaced face, scrolling sideways rather than wrapping,
  with a *Copy* button in the block's corner that puts the code on the clipboard, as the web's
  code blocks have; the code is one colour where the web colours it by language. A table's
  widest columns wrap to fit the phone, and a table with too many columns to fit even so scrolls
  sideways in its box, as the web's does. The web UI's log-level filter is a menu on it: *Minimal* (the words alone, the
  default on a phone), *Condensed* (each tool call as one line naming the tool and what it was
  given) and *Verbose* (the tool traffic whole, rendered the same way); the web's *Show Logs* is
  the logs screen in the menu. The page reads the newest hundred messages, each whole up to
  100,000 characters (`GET /api/v1/sessions/:id/conversation?limit=&full_content=true`), and
  *Show earlier* reads a hundred more each time: the window widens to the server's 200, then pages
  back from there to the first message (`before=`). While the page is open it reads the last
  twenty messages and joins them to what is on screen, reading the whole window again only when
  more arrived than that. Opening a session marks its
  notifications read and touches it as last touched, as the dashboard's page does
  (`GET /api/v1/sessions/:id?viewed=true`), and the Inbox badge follows.
- **Says why a session is waiting**, under the header, as the web page's header does: the spot
  gate's hold or quota pause, a turn queued for a worker, an account pool out of quota or logged
  out, a starvation-lane admission, a renewed MCP grant the agent has not picked up, an MCP server
  that needs authorizing, an approval request that expired or was lost, and the wake-up a session
  is asleep on (the one banner the web page does not draw). The words are the server's — `waiting`
  on `GET /api/v1/sessions/:id`, the web partials' own sentences — so the phone says what the page
  says, and the banners change as the page reads again. Each shows its headline and first
  paragraph, with the rest behind *More*, amber for a warning and sky for information. A banner's
  one control does what the web button does: *Make this session priority* promotes it (which
  starts a waiting session), *Force* stops the turn that most recently took a worker thread and
  gives the thread to this session's queued turn, after a confirmation in the web page's words
  naming that turn (`POST /api/v1/sessions/:id/force_start` with the `expected_victim_id` it
  named, so a different turn is never the one stopped; a refusal shows the server's reason),
  *Reconnect now* sends the reconnect message as a follow-up, and *Authorize in the browser* opens
  the session's web page, since MCP OAuth is a browser round-trip. A banner the app does not know
  is still shown, without a control.
- **Manages the queue**: the messages waiting for the turn in flight to end, in delivery order,
  each with *Send Now* (ending the turn), *Edit* and *Delete*; *Manage* opens the whole queue to
  drag into a new order or swipe away. An edit is recorded as your message when the app acts on
  your behalf, as the web UI records one. The app adds to the queue only through a follow-up.
  Above the queue, read-only as on the web, are the messages that were **never delivered**
  (`status=undelivered`): the session was archived before they went, or Zimmer retired a notice
  whose news had already gone stale.
- **Shows the logs** (*Show Logs*, newest first, fifty at a time) and **the subagents** a session
  ran (*Subagents*), each transcript read into messages.
- **Detaches an "also senior" link** from the hierarchy, after a confirmation, as the web UI's
  amber chip does.
- **The session menu** (the ⋯ button) is the web UI's mobile *Session actions* sheet, in its order:
  Quick Router, Edit Notes, Show Logs, Subagents, View PR, Snooze until… / Hide / Put back on the board,
  CarPlay fit (the mark in force and the server's line for it, then *CarPlay-ok* or *Laptop only*,
  each with its reasons, and *Clear*; a `human` mark, and one a standing mark outranks is reported
  as kept), Refresh
  Transcript, Copy Transcript (the whole transcript as text), Pause Session, Restart Session. Then what the web UI's metadata block and Ranked view
  edit: Rename, Modify Goal (the catalog's goals by name, or your own words), Effort (the levels the session's model accepts, or the model
  default), Model (the models the session's runtime lists), *Modify MCP Servers, Skills, Hooks,
  Plugins* (a submenu with an item a kind and its count, so the menu stays short enough to show
  its last items; the page's rows are the main way in; each a checklist of the whole
  catalog, searchable by name and description, an unavailable MCP server listed last with its
  reason, a chosen id the catalog no longer lists shown unticked, since the server refuses a list
  naming it, so saving drops it; saving replaces the
  session's list, as the web's does, from the next turn; a server that needs OAuth is named with
  a link to the session's web page, where it is authorized), the web page's *Scheduling class* select
  (*Derive it*, which clears the class chosen for the session so its genesis decides again and
  names the class that gives; *Priority*; *Spot*; each sent as the web select sends it, the class
  alone with the precedence left as it is, `PATCH /api/v1/sessions/:id` with `scheduling_class`,
  `null` for *Derive it*; a change that makes a waiting session priority starts it, as the
  server does on any change into priority), *Precedence* (the session's rank in the spot queue,
  higher worked first, with the web page's note on what it does for this session), the
  heartbeat (the web's heart and its popout: on or off, and *Beat every* from 30 seconds to an
  hour, `PATCH /api/v1/sessions/:id/heartbeat` with `interval_seconds`, which leaves it on or off
  as it is), Generate Status Summary when there is none, and Open in browser. *Snooze until…*
  ends in *Custom…*, as on the row. A trashed session's header says when its restore window closes. A promotion that could
  not start the session says why. The star and the trash (or restore) are in the toolbar.
  The header carries what the session has spent, beside the id, as the web header's muted
  `session_cost_badge` does: `GET /api/v1/costs?session_id=` from the day the session was made
  to today (the server caps `days` at a year but takes explicit bounds), the total at list
  price, three places under a dollar, and nothing at all for zero — a session not swept into the
  ledger yet is not free. It is read beside the page on each load, not on the polls between.
  The metadata line adds "compacts at N tokens" for a Claude Code session whose auto-compact
  window was set to something other than the default; the editor itself has no API route.
- **Sends a follow-up** from a box at the bottom, with quick replies for the common answers.
  Typing "/" at the start of a line or after a space opens the web composer's typeahead in the
  quick replies' place: the session's own catalog skills that a person may invoke
  (`user_invocable`, from `GET /api/v1/skills`), narrowed as you type by name or description,
  names starting with what you typed first, ten at a time; a tap puts `/name ` in the box. A
  follow-up to a session mid-turn is queued, and the app says so; touch and hold the button to
  *Send Now* instead, which ends the turn in flight (`force_immediate`, the web UI's Send Now).
  A second message queued during a turn joins the first and they arrive together; *Queue as a
  Separate Message*, in the same menu, gives it a turn of its own.
  It is recorded as your message if the app's connection acts on your behalf (below).
  What you type and do not send is kept per session for seven days, across leaving the screen and
  relaunching, as the web UI keeps a composer's draft.
  The box is there from the page's first frame, before the session has been read, so you can
  start typing while the page loads. *Send* waits for that read, and the box goes once the read
  says the session takes no follow-up (or if the read fails).
- **Shows every action at the tap.** Nothing you do waits for the server before the screen
  shows it. A row swiped to the trash leaves the board as your finger lifts, with *Undo* offered.
  A snooze, a hide, a restore, a rename, a restart, a pause, a heartbeat switch or a promotion
  changes the row as it is tapped, and a dragged row stays where it was dropped. A follow-up
  leaves the composer and sits under the conversation marked *Sending…*, then *Sent* or *Queued*.
  A prompt's card goes as it is answered; a queued message leaves the queue as it is deleted or
  sent now; a notification reads as read, or goes, as it is swiped; a trigger's switch moves as
  it is flipped. The Quick Router, the new-session form and *Fork from Here* open the session's
  page as the start is asked for, titled *Starting…*, with the words on their way, and the
  session fills the page in once it exists. Each of these asks the server after showing, and the
  server's own answer replaces the guess.
- **Puts an action back when the server refuses it.** When the server refuses, or cannot be
  reached, the screen shows what it showed before: the row returns, the switch moves back, the
  card comes back, and the refusal shows over the screen. A message that was not sent stays under
  the conversation marked *Not sent*, with *Try again* and *Edit*, which puts the words (and the
  photos and files) back in the composer. A session that did not start says so on its page, with
  *Try again*, and for a Quick Router start *Edit*, which puts the words back in the Quick Router.
  Nothing typed is lost to a refusal. A refusal the server has to make before anything goes, a
  trash over queued messages, asks first: the session's page asks before it closes, and a row
  trashed from the board comes back for the question. A refusal stays over the board while the
  board reads itself in the background; your next action, a pull to refresh, a change of filter
  or view, or coming back to the app clears it.
- **Never lets a read undo an action.** A read of the board or the page that lands while an
  action is out keeps what the action showed. The actions in flight are laid over every read
  until each is answered, so a slow answer never puts a trashed row back, and *Undo* tapped
  before the trash has been answered waits for that answer rather than asking the server to
  restore a session it has not archived yet.
- **Keeps itself current.** A session's page reads again every five seconds while a turn is
  running or about to start, and every twenty otherwise (not while the queue's manager is open,
  and never for a session in the trash); the board reads again every fifteen seconds while it is
  the screen in front and you are not selecting or reordering (ten seconds after a read that
  failed). Both read at once when the app comes back to the front — opening it, unlocking the
  phone, switching back from another app — and the board tries again two seconds later if that
  read fails. The board's own clock skips its reads while the app is in the background and
  starts again from the read on return, so a tick that comes due as the phone wakes the app,
  before its network is back, never takes the place of the read on opening it. The board also
  reads whenever you close a session's page, and when you choose the Sessions tab again (unless it was read in the last five seconds), so a
  session trashed on the web, by a router or by its own agent leaves the board as you return to
  it. A read never replaces the board once a later read has, nor when it was asked before a row
  action on the phone, so a slow answer never puts a trashed row back.
  The web UI streams these changes; the app asks, so a change on a board you are looking at can
  take up to fifteen seconds to show. A session
  opens on its status summary. Its transcript opens at the newest message, as the web UI's
  transcript does, however you get there: the *Transcript* chip, *Newest message* in the summary
  card, or full screen. It keeps scrolling until the end of the conversation is in view, so a
  long one that is still laying out does not stop partway. It follows new messages while you
  are at the end; scrolled back, it stays where you are.
- **Keeps every part of a session's page a tap away.** A strip pinned under the navigation bar
  has a chip for each part the page draws: *Overview* (the top), *Hierarchy* and *Human messages*
  (when the details card has those rows) and *Transcript* (the newest message). A chip scrolls
  there and opens the row if it is folded, so on a long transcript the hierarchy and the human
  messages do not sit a hundred messages up. The chip for the part being read is filled. On a
  phone's width the words shorten (*Top*, *Humans*), and at the largest text sizes they become
  symbols. The web UI's session page has no such strip.
- **Reads a transcript full screen.** The button at the end of the strip covers the page with the
  conversation alone, without the header, the cards or the composer. It opens at the message you
  were reading on the page, or at the newest if you had not scrolled into the transcript. *Done*
  goes back to the page at the message you reached.
  Full screen is never remembered: a session always opens on its page.
- **Attaches photos and files** to a message with the paperclip beside the box: *Photo Library*,
  *Choose Files*, or *Paste Image* when the clipboard holds one (the
  web composer takes a pasted image; iOS asks whether Zimmer may paste from the app it came
  from), up to 20 and 75 MB altogether, shown as chips you can remove before sending. Photos,
  picked or pasted, go as JPEG, scaled down if needed to fit the 10 MB image limit; the library's own HEIC is not a
  type the server keeps as an image. A file from Files whose bytes are a PNG, JPEG, GIF or WebP goes
  as an image, anything else as a file the agent is told to read, as the web composer's two pickers
  send them. Anything that would be refused, or could not be read, is named rather than dropped
  quietly. They go with the message however it is delivered: now, queued behind a turn, or with
  *Send Now*.
- **Answers an MCP server's prompt** (an elicitation). A session stopped on one shows an
  *Approval Needed* card above the conversation, as the web UI shows its banner. Tapping it opens the prompt's
  form, one control per field in the banner's order: a switch, a menu of choices, a number or a
  text field. *Accept* sends the fields. A required field left empty is refused in the app, by name,
  before anything is sent, and so is a required switch left off: an accept carrying `false` there
  is read by the server as a refusal ([elicitation](/sessions/elicitation/#accept-and-a-required-yesno)). *Decline* refuses, and *Dismiss Without Answering* tells the server
  nobody decided; the sheet closes and the card goes as the answer is given. Only a connection
  that acts on your behalf may answer. A relay-only one gets the server's refusal over the page,
  with the card back.
- **Forks at a message.** Touch and hold a message for *Fork from Here* (and *Copy Whole Message*). After a
  confirmation, the fork's page opens on top at once, on the message it forks from; the fork, a
  new session holding the conversation up to that message, fills it in once the server has made it.
- **Merges.** On a session whose newest PR is open with CI green, *Merge* is a swipe right, a long-press item, and the first item in the session menu (*Merge #1261*). After a
  confirmation, the session is told it may merge (`POST /api/v1/sessions/:id/authorize_merge`). The
  tap is the sign-off, and it is recorded as your message. Only a sign-in that acts on your behalf
  may give it; a relay-only one shows the server's refusal. The app does not show a *Merge sent*
  state: a second tap is answered "already authorized" and sends nothing.
- **Trashes** a session as the web UI's Trash does: no question first, and an *Undo* on the board,
  shown for 30 seconds as the web UI shows it (`UNDO_ARCHIVE_WINDOW`), which restores the session
  — the row back as it read before the trash, at once. From the session's own page, the page
  closes as the trash is tapped, as the web page leaves for the board.
  A session with a turn in flight goes outright, ending the turn
  (`POST /api/v1/sessions/:id/archive` with `end_turn`). A session with messages queued for it is
  asked about first, naming the discard: the web UI's *Archive anyway* (`force`). Undo does not
  bring back discarded messages or resume an ended turn.
  Restores one from the trash.
- **Starts a session from a sentence** through the Quick Router, and opens it at once. The Quick Router is
  where the web UI puts it: a field pinned to the foot of the Sessions screen ("What do you want
  to do?", the web board's prompt box), and a button in the bottom-right corner of every other
  screen (the web's bubble), which opens the sheet. The sheet is the web bubble's panel: the
  words, photos and files from the paperclip, and under *Advanced* the harness, the model and
  *Run as spot* (wait for quota room, at the top of the spot queue), each picker leading with
  the default rather than preselecting it. While the field has the keyboard, an X on its left,
  across the field from send, empties it and puts the keyboard away, as the search box's *Cancel*
  does. The bar has its own paperclip at the end of the field: photos (the library, or an image
  pasted) and files attach right there, show as chips above the bar, and go with the words, so
  nothing is behind a second screen. The sparkles in the bar open the sheet with the words typed
  and the files attached so far. A start from the sheet empties the bar too; closing the sheet
  without starting (*Cancel*, or a swipe down) gives the bar the sheet's words and attachments,
  edits included. A failed start's *Edit*, or a refusal of one asked for in the background, puts
  its attachments back in the sheet with its words. The sheet cannot
  be closed while a start is in flight, and a failed start keeps the words where they were
  typed. Opened from a session, the new one threads under it (*Thread under #id*, the bubble's
  `parent_session_id`), which you can switch off, and carries that session's page, as the bubble
  sends the page it was typed on ("Page context is included: …"): its web URL and title as
  `page_url` and `page_title`, and five facts off the header — id and title, status, agent root,
  class, goal — as `page_context`, which is what makes the server wrap all three into the prompt.
  That is much less than the bubble sends, which is the page's DOM reduced to markdown, up to
  20,000 characters; from the board and the other tabs no page goes. *Open the session when it
  starts* is on, the bubble's *Submit & Open*; off, the bubble's plain *Submit*: the session starts
  and the screen stays, which the endpoint allows since it answers with the id and never
  navigates. The class goes only as *Run as spot*; a native start the server classes priority. All
  of it goes to `POST /api/v1/quick_router`. **Or from the full form** (the
  pencil in the Sessions toolbar): the web UI's new-session form, with agent root, runtime,
  model, reasoning effort, the auto-compact window (for Claude Code alone, as the web shows it;
  blank is the default, 200,000), prompt, title, goal (a predefined one or your own words),
  scheduling class, precedence (blank is 0; a value that is not a whole number is refused in the
  form), the MCP servers, skills, hooks and plugins, each starting at the root's defaults, and
  *Clone Only*, which sets the clone up with no first turn (`clone_only: true`; the prompt is
  dropped, as the web button drops it, and the session opens needing input). The prompt and
  title fields are there before the catalog has been read, and the root, model and goal pickers
  fill in around them; *Create* waits for a root. The class starts at
  *From its origin*, the web form's shape, and sends nothing: `POST /api/v1/sessions` classes a
  create from the app priority when it says no class — a person is waiting on it as they are on
  the web form's — so the option says so, and *Priority* and *Spot* choose. The create is
  retry-safe (`idempotency_key`), and its prompt is recorded as your message when the app acts
  on your behalf.
- **Has the web UI's other pages as tabs**, their rows in the board's shape (one surface, hairlines,
  compact ages). *Inbox* is the notifications inbox, with the unread count on its badge: each row
  is the kind as a small label, the session's title, and its status, id and age; unread rows are in
  the full ink with a dot. Tap one to open its session (and mark it read), swipe to mark one read or
  dismiss a read one, and mark all read or dismiss all read from its menu. *Triggers* lists each
  trigger with what fires it on one line (two at most), its root, when it last fired and how many
  sessions it has made; turn one on or off (a trigger that is off reads in the quieter ink), run it now, or open its
  last session. Tap one for its page (`GET /api/v1/triggers/:id`), which shows what the web
  page shows: its status and the labels beside it (*Re-uses session*, *Enqueues messages*,
  missed fires and the rest), why it failed and a *Re-arm* switch if it did, when it last fired
  and the session it last started, each condition and when it last fired, the agent root
  (flagged when the catalog has no such root), the re-use settings, *Skip while pending* with
  the web page's note when it is inert, the coalescing window in force (*(default)* when
  inherited, and whether it is inert), missed fires and since when, the burst cap, the
  scheduling class its sessions get and whether it was set on the trigger, its precedence, the
  MCP servers, skills, hooks and plugins its sessions are configured with (a name the catalog
  no longer resolves is flagged *not in catalog*), the goal and prompt template, and the ten
  sessions it made most recently. *Run Now* is the web page's panel: a template that names
  `{{variables}}` opens a sheet with a field for each, optional, and the run carries what you
  typed (`variables` on `POST /api/v1/triggers/:id/invoke`); a template without any asks for a
  confirmation. The plus on the list and *Edit* on a trigger's page open the web form as a
  sheet (`POST /api/v1/triggers`, `PATCH /api/v1/triggers/:id`): the name, the conditions —
  each card's fields by its type, with the Slack channel picker fed by
  `GET /api/v1/triggers/channels` and a typed id when it cannot be —
  the agent root, the four catalog lists, the goal, session re-use, scheduling class,
  precedence, the burst cap, the coalescing window, skip while pending and the prompt
  template, in the web form's order and words. A refusal (422) is listed at the top of the
  form in the server's words, as the web form lists it, with nothing saved, and the form scrolls
  up to it. *Delete* on the page asks the web page's question first (`DELETE /api/v1/triggers/:id`). *Enqueue messages*
  and *Resuscitate archived* are shown, not switched: they stay on the trigger's web page
  (#1318), which *Open in browser* gets you to. A trigger's model and effort are neither shown nor
  set in the app; they are on the web page too. If a trigger sets a model, moving it to a root on
  another runtime in the app is refused until you change the model there. *More* holds *Token Spend*, *Health* and *CLIs*. *Token Spend* is the
  web page, section for section, from the whole of `GET /api/v1/costs`: the ledger's coverage
  (backfilled, running with its progress, queued, or not yet, and what the ledger covers since),
  the total with the tokens, API calls and ad hoc share beside it, the unpriced-models warning,
  where the money goes by kind of token, spend by day as a chart (tap a bar for that day's
  sessions-against-ad-hoc split, tokens, calls, biggest roots and models), by agent root with
  each root's calls, tokens, per-call cost, share and estimated context-feature split, the
  context features table with its unattributed line and coverage, the experimental settings'
  cohorts with their sample sizes and the comparison only when both sides clear the bar, by
  model, main thread against subagents, by runtime, ad hoc calls by source, the most expensive
  sessions with their titles, calls and tokens, each a tap away, and the burn rate by harness
  and model. Its window is one of the web page's horizons (24 hours to a year) or a range of
  calendar days from the two date fields, both ends included, in the phone's time zone. Tap an
  agent root to narrow the whole page to it, or, on the page for every root, swipe a session and
  choose *Only This*, the web page's drilldown; the page then says what it covers, and *All
  agent roots* widens it again. A narrowed page drops the experiments and burn rates, as the web
  page does. *Sweep now* (*Re-scan history* once a sweep has finished) is the web banner's button:
  it asks `POST /api/v1/costs/backfill` for the sweep, the banner shows the run queued or in
  flight at once, and the screen reads the ledger again every few seconds until the run is done,
  so the "swept … ago" line is the one the web page shows after. *Health* is the web page's every section, in its
  order, from `GET /api/v1/health`: the overall status; queue recovery mode (on or off, what it
  halts, and when on, since when, who entered it, why, and when it resumes); process counts
  and the orphan list; session totals, failure rate and the status, error-category and
  failure-reason breakdowns; queue depth, jobs per hour, last finished, the queue statistics and
  the backlog breakdown by queue and job class with the head of line, workers and the database
  pool; network egress with its resolver and when it was checked or degraded; agent
  authentication; the SIGTERM and API-error auto-retry panels with their counts, rate-limit
  status and quota notes; every retry budget; the post-deploy task table with each task's
  status, attempts, last run, progress and error; cron freshness with the keys behind, the keys
  that stopped and recovered, and every key's schedule and ticks; log retention; root data by
  namespace; the warm clone pool's targets and the warm router process; webhook ingest per
  source; and the recent failures, errors, SIGTERM events and API-error events, each session a
  tap away. The two alerts the web layout puts on every page, *Queue recovery mode* and
  *Network egress degraded*, head the Health screen and the sessions board while they are up;
  the board re-reads them from the health report at most every five minutes, and a visit to
  Health refreshes them. Health's operator actions are the web page's buttons, in the sections
  the page puts them in and with the page's confirmation wording: *Clean Up Orphaned Processes*
  under the orphan list, *Retry Failed Sessions* under the session breakdown, *Trash Sessions
  Older Than 7 Days* in Maintenance Actions, *Halt Job Processing* with its reason and auto-resume
  minutes, and while halted *Resume Job Processing* and *Extend*, *Re-arm and run now* under the
  post-deploy tasks when one has failed or none has run, and in Queued Job Maintenance a
  *Reschedule* (with its delay) and a *Discard* per job class with jobs ready. Each answer stays
  under its button in the server's words (what was terminated, retried, trashed, re-armed,
  discarded; "Queue recovery mode is on until …"), and the report is read again so the counts
  move; the page then scrolls to the section that answered, because a halt or a resume re-lays
  out the whole page (the banner comes or goes, the section grows or shrinks) and the answer would
  otherwise land out of sight. The thirty-second cooldown on cleanup, retries and trashing is shown in place as the
  server's "Please wait 30 seconds between actions", not as a failure. Two differences from the
  web panel: the queued-job rows come from the report's ready-by-job-class breakdown (the API has
  no listing by class *and* queue), and the count a discard or reschedule carries is read from
  `GET /api/v1/health/queued_jobs` the moment before the question, so the server's count check
  refuses an action on a set that moved since. The two dashboard links in Maintenance Actions are
  web pages. *CLIs*, also under More, is the web page: the banner (all tools ready, or how many
  need attention, which is also the red count on the More row, as on the web board's CLIs
  button; the row's count is read each time More comes to the front), when the worker last
  checked, and per tool its version, Installed and Authenticated badges, the install hint when it
  is not installed and the sign-in hint (or the environment variable to set) when it is installed
  and signed out, each with Copy. *Refresh* queues a fresh check and the status line reads
  *Refresh queued* until a read carries a check newer than the one on screen — the screen reads
  again every few seconds for a minute, and a pull reads again at any time. *Clear Cache* queues
  the worker's npm and pip cache clear, without a confirmation, as on the web. The web page's
  *Connect to Server* card is not in the app: it prints the box's Tailscale address, which the
  API does not carry, and a copyable `ssh` line that does not connect would be worse than none.
  sessions it has made; turn one on or off (a trigger that is off reads in the quieter ink), invoke it now (after a
  confirmation, then open the session it started), or open its last session. Tap one for its page
  (`GET /api/v1/triggers/:id`): its status and the web page's labels beside it (*Re-uses session*,
  *Enqueues messages*, missed fires and the rest), why it failed and a *Re-arm* switch if it did,
  when it last fired and the session it last started, each condition and when it last fired, the
  agent root (flagged when the catalog has no such root), the re-use settings, the goal and prompt
  template, and the ten sessions it made most recently. *Enqueue messages* and *Resuscitate
  archived* are shown, not switched: the API that would switch them is the trigger update, which
  the app's token does not open. Creating and editing a trigger, and those two switches, stay in
  the browser; *Open in browser* on a trigger's page gets you there. *More* holds *Costs* and
  *Health*, read-only. *Costs* is the window's total, spend by day as a chart, by agent root and by
  model, and the most expensive sessions with their titles, calls and tokens, each a tap away. Its
  window is one of the web page's horizons (24 hours to a year) or a range of calendar days from
  the two date fields, both ends included, in the phone's time zone. Tap an agent root to narrow
  the whole page to it, or, on the page for every root, swipe a session and choose *Only This*,
  the web page's drilldown; the
  page then says what it covers, and *All agent roots* widens it again. The burn rate by harness
  and model is on the web page only: `GET /api/v1/costs` does not return it. *Health* is the
  overall status and each section's; its operator actions stay in the browser.
- **Manages inference accounts** (*More* → *Inference*), the web UI's Inference page over
  [`GET /api/v1/inference`](/extend/rest-api/#inference): the runtime tabs (Claude Code, Codex,
  Pi), each account's card with its *Current* marker, status badge, quota hits, the credential
  verdict ("Credentials verified against Anthropic 3 days ago", "Token refused"), and its 5-hour
  and 7-day bars with their reset lines; the dry-pool banner when nothing can serve; the pool's
  counts and averaged windows; and the rotation log, each session a tap away. *Refresh* re-probes
  one account (a failed probe says so on the card). *Switch* and *Delete* ask first in the
  web page's words, and the change persists on the server. *Add account* creates one (email,
  priority, and for Codex an optional API key) and, for an OAuth account, goes straight into the
  login sheet, which *Authenticate* opens for any account: it polls every two seconds as the
  page's poller does, offers the verification link to open, shows a Codex one-time code with
  *Copy* or a field to paste a Claude authorization code back, and says when the credentials were
  captured, with *Cancel* the whole way. On the Claude Code tab the three policy forms follow — the
  spot gate's six knobs with the live decision and its hold lines, the backlog top-up's four with
  the monitor's clocks, and the genesis kinds no trigger starts with *Make spot* / *Make priority*
  and *Reset to defaults* — each saving the whole form and showing the server's refusal in place
  ("Spot max concurrent sessions must be less than or equal to 100"). The Pi tab shows the
  OpenRouter key's state (set or not, and where it resolves from) and never the key; the key is set
  in the secrets console, not in Zimmer, and *Refresh All* stays on the web page. Every write takes the app's sign-in on a
  grant that acts as you; a relay-only grant sees the server's 403 under the control it tapped, and
  the login sheet stops polling on it and shows the same sentence.
- **Settings: the page's Sign-in card, API keys, Session Defaults, Experimental, MCP Apps and
  Deployment Information.** *More → Settings* opens on the page's Sign-in card, read from
  `GET /api/v1/me`: the server this phone is signed in to, *Signed in as <email>*, how this
  connection acts (*acts on your behalf* or *relay only*), and — on a sign-in acting as you —
  *Authenticator set up 3 weeks ago* and *8 recovery codes left*; then *Sign out* and *Sign out
  everywhere*, which asks first and, since the server revokes this phone's connection along with
  every browser, signs the app out. Under it, *API keys & connections* opens the **Settings → API
  keys** page as a screen: the deployment's MCP connections (`GET /api/v1/oauth_grants`; this phone
  is marked, each row carries the page's badges, *Approved by*, *Last used* and *Approved*, with
  *Make relay only* / *Let it act on my behalf* and *Revoke*, each asking first as the page does),
  the deployment's keys (`GET /api/v1/api_keys`; name, fingerprint, *Created*, the `ZIMMER_API_KEYS`
  and *Agent sessions use this key* badges, *Revoke* and *Restore*) and *Create a key* (name and what
  it opens), which shows the token once with *Copy* and the page's warning that it is the one time
  it can be shown. Every write takes a sign-in acting as you; a relay-only sign-in is refused in
  place, in the server's words, and the row stays as it was. Below the card come the page's three
  settings sections in its order and words, read and written through
  `GET`/`PATCH /api/v1/app_settings`. *Session
  Defaults* shows the page's banner (*Active global default: Claude Code / sonnet*, or *No global
  override set — using the built-in default*), a Runtime picker and a Model picker scoped to the
  picked runtime (picking a runtime resets the model to that runtime's default, so an incompatible
  pair cannot be chosen), and *Save session defaults*, enabled once something changed; picking the
  built-in pair and saving clears the override rather than storing a copy of it. *Experimental*
  lists each toggle with its title, description and the page's status line (*MCP tool search is ON
  (recommended default).*), amber when the switch is away from its default; a switch saves as it is
  flipped, the status line follows the server's answer, and a refusal puts the switch back and says
  why under it. *MCP Apps* is the master switch, the eligible remote servers as a checklist (or *No
  remote MCP servers in the catalog.*) and *Save MCP Apps settings*; a sign-in that does not act as
  you is refused with the server's message under the Save, and the switch and ticks stay as they
  were set. Below those: notifications, and the page's *Deployment Information* — the commit the
  server booted from (long-press it to copy the whole SHA), branch, commit date and environment —
  with this app's own version and build line under it. The page's other cards — Models, Zimmer
  plugins, Catalog Pins — are not in the app yet; the parity audit (`ios/PARITY_AUDIT.md`) lists
  each.
- **Talks to Zimmer, live** ([Live Mode](/sessions/live/)). The waveform button on the session
  list lands in the current conversation with voice on and the call starting, or a new
  conversation with voice on when none is open. Leaving the thread before that call connects hangs
  it up. The microphone prompt appears the first time; if
  it is refused, the call controls say so and *Type instead* still works. One tap on *Type
  instead* turns voice off in the same thread. *New conversation* on the thread's toolbar, then
  its confirmation, starts a fresh one in the thread's mode. Back leads to the Live list: whether
  Live Mode can start (and why not), *Resume conversation* for the open one, *New conversation*,
  and the recent ones. An ended thread has *Go back to this conversation*, which makes it current,
  ending the open one and bringing a call up on that one with it. A thread the call has left, or
  one that ended elsewhere with another conversation current, moves to the current one by itself. When Live Mode cannot start and nothing is open, the button stops on that
  list, where the reason shows. A conversation is one thread: typed and spoken
  lines, each tool call as a line that opens to its output (`zimmer → quick_router`), read again
  every two seconds. Typed, it has a composer with *Enable voice* beside it. With voice on, it has
  *Talk* and *Type instead*. Starting a call turns voice on for the conversation (`POST …/mode`),
  then the phone asks Zimmer for a short-lived OpenAI Realtime secret, opens a WebSocket to OpenAI with
  it, and streams the microphone up and the reply down through one `AVAudioEngine` with voice
  processing on, so the model does not hear itself. Function calls go to Zimmer and back, and
  finished lines are recorded in the thread. What to do with each Realtime event is
  `RealtimeConductor` (ZimmerKit), the same sequencing as the web's call dock and unit-tested on
  Linux. *Mute* sends silence rather than nothing: over a WebSocket OpenAI's turn detection hears
  only what the phone sends, so a microphone that went quiet would leave the turn open, stuck in
  Listening. An error during the call (an OpenAI `error` event, a response that ended `failed`, new
  settings Zimmer could not send) shows under the call's status, and in CarPlay's status row, while
  the call is still up, until a reply comes through.
  The call keeps going with the screen locked (`UIBackgroundModes` `audio`), and the car shares it.
  When the [voice engine](/sessions/live/#voice-engines) is `gpt_live_claude`, the same Talk runs
  GPT-Live as the voice over WebRTC, with Claude doing the work through Zimmer (`GptLiveCall`,
  `GptLiveConductor`). The call's screen says *GPT-Live voice · Claude reasoning*. When the chosen
  engine cannot run, the call is Realtime and the reason shows under its status. The engine is the
  *Voice engine* section of Live settings, and a row on the car's voice settings panel.
- **Says which deployment a build is for.** A Staging or development build shows a strip at the top,
  and Settings prints `env=… host=… source=…`.

Every session action above is a route on `/api/v1/sessions`. Merge is the one the app's token reaches
where an API key cannot: only a person may give it (see the [REST API](/extend/rest-api/)). Prompts
are the other exception: they are listed at `/api/v1/sessions/:id/elicitations` and answered at
`/api/v1/elicitations/:id/respond`, both opened to the app's token for this (see the
[REST API](/extend/rest-api/#elicitations)). The Health, Token Spend and CLIs actions are the routes
`accepts_native_app_tokens` opens for exactly them (`Api::V1::HealthController`,
`CostsController#backfill`, `ClisController`): each is a button the web page offers any signed-in
person, and the phone is that person's other screen.

### Not in the app yet

The web composer's camera button is not in the app yet: taking a photo cannot be exercised in the
simulator, so it waits on a change verified on a device. Switching a trigger's *Enqueue messages* and
*Resuscitate archived* (the app's token reaches a trigger's toggle and invoke, not its update), and
saying whether re-arming a failed trigger fires it again (the trigger JSON does not say whether a
one-time wake was already spent; the web page does) come in their own change. The trigger
form's schedule *Time* is typed as `HH:MM` rather than picked, and a one-time schedule's date
and time are read in the phone's clock, then interpreted in the zone the form names, as the
web's `datetime-local` field is. So does the rest of the web card's refresh: on the
web it also resumes a failed session and sends the continue nudge to a stalled waiting one, but
`POST /api/v1/sessions/:id/refresh` only re-reads the transcript, so the row's refresh is
*Refresh Transcript* and a failed session is restarted with *Restart Session*. On the hierarchy,
the web says why a row is *drawn under* a session that did not spawn it — reached through a
senior, or placed there because the tree was cut short — and the app says only that it is: the
hierarchy nodes do not carry `ceiling_placed`. The admin pages (API keys, connectors, settings)
stay in the browser; *Open in browser* on any session gets you there.
hierarchy nodes do not carry `ceiling_placed`. The Settings sub-pages other than API keys
(inference accounts, connectors, the model catalog, Zimmer plugins, catalog pins) have no app
screen yet and no API for most of it; `ios/PARITY_AUDIT.md` lists each with what it needs. *Open in browser* on any
session gets you there meanwhile.

Parts of the web session page wait on the API carrying them. The conversation endpoint returns
each message's role, words, time and whether it holds a tool call or result, and nothing else, so
the transcript's thinking blocks, compaction markers, errors, runtime notices, queue events and
image badges are not on the phone. The web composer's "/" also offers the skills and commands
found in the session's own clone (`.claude/skills`, `.claude/commands`), which no API route
returns; the app offers the session's catalog skills alone. The web header's per-session push
notifications bell and the *Context window* (auto-compact window) editor have no API route (the
window is set on the create form and read on the page, not edited), and the
session JSON does not say whether push is on; *Derive it* cannot name the genesis's class while a
class is chosen, because the API reports only the class in force. A precedence changed from the
app is logged as "Precedence set via the REST API to … (was …)", where the web page writes
"Precedence set to … (was …)", and a class change as "Scheduling class set via the REST API to …
(was …)", along with any precedence that moved with it. The
Ranked row's inline precedence field is not on the phone's row: the rank is read there and edited
from the session's page. The session's cost is one more read per page load; the board's rows carry
no cost, since `session_json` does not.

## Deployments

One install can be signed in to several Zimmer deployments at once and show one at a time, the way
the Slack app switches workspaces. No deployment is built in: you add each one by its address.

- **The switcher.** The board's top-left corner shows the deployment you are in as an avatar: its
  initials on a colour of its own, the same on every launch. Tapping it opens a half-height sheet
  listing every deployment with its name and host. The current one is ringed and ticked. Tap
  another to switch, or tap *Add a deployment* at the foot. The same sheet opens from *More →
  Deployment*, and from the sign-in screen of a deployment whose sign-in has ended.
- **Adding one** asks for its address (and its app host, if it has one), then runs that
  deployment's own sign-in: its edge login first when it has an app host, then its Zimmer OAuth.
  It joins the list, in front, only once both have finished. A cancelled or failed sign-in
  forgets what it stored and changes nothing else. Spaces, line breaks and invisible characters
  a paste brings along (zero-width spaces, a byte-order mark) are dropped from the address. Each
  try starts with no error showing, so closing the sign-in sheet leaves none behind. An address
  that is already on the list switches to it instead.
- **Edit** in the sheet reorders the list or removes a deployment. A row's long press renames it
  (on this phone only; an empty name puts back the host) or signs out of it. Signing out of a
  deployment, from the sheet or from *Settings → Sign out*, asks first, then revokes this phone's connection on that
  server, unregisters the phone from its pushes and forgets its drafts and board settings here.
  Then it comes off the list, and the next deployment comes to the front. The others stay signed in.
- **A deployment whose sign-in ended** (its connection revoked, its refresh token expired) stays on
  the list. Its screen offers *Sign in* to the same addresses, *Switch deployment*, and *Remove*.

**What a deployment holds stays with it.** Each one keeps its Zimmer tokens and its edge login
under Keychain items of its own, and its drafts, board filters, view and push registration under
UserDefaults keys of its own. Switching builds a new connection from that deployment's items and a
new set of screens, so no row, draft, open sheet, navigation path or request in flight carries
over. A Live call on the deployment you leave is hung up first. Its call log is sent to that
deployment before the switch, and whatever cannot be sent then is dropped rather than sent to the
next one. CarPlay's tiles and its warm connection are read again from the new one. Two things are
the phone's rather than a deployment's: the call log's level (the last one any deployment set) and
the address the sign-in screen offers first (the last one signed in to).

**Links from other apps.** The app registers the `zimmer` URL scheme, so another app on the phone
can open a Zimmer page in it rather than in Safari; Strad's composer builds its *Open in Zimmer*
button on it. The link is `zimmer://open?url=<the page's https URL, percent-encoded>`, for
example `zimmer://open?url=https%3A%2F%2Fzimmer.tadasant.com%2Fsessions%2F123`, and the page opens
exactly as a link tapped in a transcript does. If the page is on a deployment behind the one in
front, the app switches to it first. A page on a deployment that is not on this phone, or one the
app has no screen for, opens in the browser, and so does a page whose deployment is signed out.
`zimmer://sessions/<id or slug>` opens a session on the deployment in front, and does nothing with
no deployment on the phone. A `url` must be percent-encoded. One that is not
https, or a link in any other shape, does nothing.

**Universal links.** A plain `https://<zimmer>/sessions/123` link tapped in Messages, Mail, Notes
or Slack opens the app, once two things are switched on. The server publishes
`/.well-known/apple-app-site-association` when `ZIMMER_IOS_APPLE_TEAM_ID` is set to the Team ID
that signs the app (`ZIMMER_IOS_BUNDLE_ID` overrides the bundle id, `com.tadasant.zimmer` by
default). Until then it answers 404 and claims nothing. The file is served outside the sign-in gate
with no redirect, as Apple requires, so an edge in front of the whole host has to let that one path
through. The build signs in `com.apple.developer.associated-domains` with `applinks:<host of
ZIMMER_IOS_WEB_BASE_URL>` when the `testflight` environment's `ZIMMER_IOS_UNIVERSAL_LINKS_ENABLED`
variable is `1`. Set it only after Associated Domains is ticked on the App ID, because an
entitlement the App ID lacks fails the build to sign.

iOS reads the hosts from the signed build, so adding a deployment in the app does not make its links
open there. To cover more deployments, set the `testflight` environment's
`ZIMMER_IOS_EXTRA_UNIVERSAL_LINK_HOSTS` variable to their hosts, separated by commas or whitespace:
`zimmer.example.org, zimmer.example.net`. Each gets its own `applinks:` entry after the first. A
value with a scheme, port, path or wildcard fails the build before it archives. Unset, the build
names the one host. It is read only while `ZIMMER_IOS_UNIVERSAL_LINKS_ENABLED` is `1`. Each of those servers has to publish its own association file, with the Team ID
that signs this build. The hosts are printed in the workflow's log, which is public on a public repo.

The file claims the pages the app has a screen for: `/`, `/sessions`, `/sessions/<id or slug>`,
`/sessions/new`, `/notifications`, `/triggers`, `/triggers/<id>`, `/token-spend`, `/health`,
`/clis`, `/settings`, `/settings/api_keys` and `/live`. Everything else stays in the browser,
including `/mcp`, `/api`, `/oauth`, sign-in, `/triggers/new` and any deeper page such as `/sessions/123/edit`. The
list is `IosAppLinks` in the Rails app, and it mirrors `ZimmerLink`. A claimed link arrives at the
app as the https URL and opens the same way a `zimmer://open` link does.

iOS does not use a universal link when the URL is typed into Safari, opened from a bookmark, or
reached from a link on the same site. For those, the web UI shows a slim **Open in app** bar on an
iPhone, on a claimed page, once `ZIMMER_IOS_APPLE_TEAM_ID` is set. It links to
`zimmer://open?url=<this page>`. It is a link you tap, never an automatic redirect: a web page
cannot tell whether the app is installed, and without the app Safari answers that link with an
error. Its &times; hides it on that browser for good.

**Updating from a single-deployment version** turns the deployment you were signed in to into the
first entry on the list, named by its host. Its sign-in, edge login, drafts and settings stay
under the storage names they already had, so nothing moves and nobody signs in again.

## Two origins

A deployment can serve the app from two origins:

- **The web origin** (`zimmer.tadasant.com` for Tadas's) is where you sign in. `/oauth/authorize`
  runs there, and it is the OAuth issuer.
- **The app origin** (`zimmer-app.tadasant.com`) is where every machine call goes: `POST
  /oauth/token`, `/oauth/revoke`, `/api/v1/*`, and the edge handoff below. It is a separate hostname
  through the same tunnel to the same Rails, guarded by its own Cloudflare Access application that
  admits only the deployment's Google policy. There is no service token and no bypass.

A deployment without an app host uses one origin for both, and there is no edge sign-in.

The App host field sits under a collapsed row on the first sign-in and Add a deployment screens, so
it is easy to leave empty on a deployment that needs one. The token call then goes to the web origin,
where Access refuses it, for example with a 401 carrying `cf-access-aud`. With no app host there is
no edge sign-in to redo, so a refused token or API call says the deployment likely needs an app host.
After a first sign-in or add refused this way, the App host row opens, unfocused so the keyboard does
not cover the message. The "sign in to the edge again" message is for a deployment that has an app host whose
edge credential was refused. A deployment already on the phone can't take an app host in place; see
[Limitations](/limitations/#an-ios-deployments-app-host-cant-be-added-after-the-fact).

## Signing in

On a deployment with an app host, the app signs in twice, and the two credentials stay independent.

**The edge first.** The system sign-in sheet opens
`https://<app origin>/native/access-handoff?state=<random>`. Access runs its own Google login and
forwards the request with the `Cf-Access-Jwt-Assertion` it minted. Rails checks that assertion
(`NativeAccessAssertion`):

- an RS256 signature from a key in the team's JWKS at `/cdn-cgi/access/certs`, cached for an hour;
- `iss` equal to the team domain (`ZIMMER_NATIVE_ACCESS_TEAM_DOMAIN`, default `tadasant.cloudflareaccess.com`);
- not expired;
- an `aud` that includes `ZIMMER_NATIVE_ACCESS_AUD`, the native app's Access audience tag. This is
  required. With the variable unset, every handoff is refused, because a JWT minted for any other
  Access application of the team would otherwise pass.

Rails then redirects to the hard-coded `com.tadasant.zimmer:/access/callback?state=…#cf_access_token=…`.
The JWT is in the fragment, which no server or request log ever sees. Anything invalid gets a 403,
and a malformed `state` gets a 400. The route has no web sign-in wall and
no CSRF check: it hands back only what Access minted for this requester, and every API call still needs
Zimmer's own token. The app checks `state` from the query, reads the JWT from the fragment, keeps it in the Keychain,
and sends it as `cf-access-token` on every machine call, never in `Authorization`. The edge passes
`Authorization` through untouched. The REST API takes the app's token only on the actions a
controller names with `accepts_native_app_tokens`, and `test/config/native_app_api_coverage_test.rb`
reads the app's Swift sources and fails unless an action behind every path the app calls accepts it. Paths are joined so that none contains `//`, which the app
host's tunnel answers with a 404.

The JWT lives as long as the deployment's Access session, 24 hours by Cloudflare's default and a month
at most. The app runs the handoff again in the last quarter of that life, a week at most: a week ahead
for a 30-day JWT, six hours for a 24-hour one. It checks at launch and every time the phone's own
screen comes to the front. It also runs the handoff when Access refuses a call: a redirect to
`*.cloudflareaccess.com`, which the app never follows, or a 401/403 page with `cf-access-aud`. The life
is the JWT's `exp` less its `iat`; without an `iat` the app waits for the expiry. Cloudflare documents
issuing a new JWT when the old one expires, and on a real phone an early handoff has brought back one
with the same expiry.
When a renewal gains nothing like that, the app remembers it across relaunches and does not open the
sheet again until the JWT has expired or Access refuses it.

The handoff is a sign-in sheet, so only the phone's screen can run it. A request the car makes with
the phone locked, or with Zimmer not in front on it, does not try to open one: it fails at once as the
edge refusing the phone. A Live call from the car that fails this way, or because Zimmer's own sign-in
has ended, is not retried. The car's tile says *Sign in on your phone* until you open Zimmer on the
phone and the next tap goes through. So that it rarely comes to that, the app schedules a phone
notification for an hour into the last week of a JWT that lives 28 days or more, *Open Zimmer to stay
signed in*; opening Zimmer from it asks for the renewal. Once an early renewal has gained nothing, the
notification comes a minute after the expiry instead, *Open Zimmer to sign in again*, because that is
when opening Zimmer helps. A shorter-lived JWT gets no notification,
which would otherwise come every few days or every day. See [Limitations](/limitations/#a-phone-used-only-from-the-car-must-be-opened-once-a-month).

**Then Zimmer**, as a public OAuth client of [Zimmer's authorization server](/auth/mcp-authorization-server/#tokens),
under the built-in `zimmer-ios` client:

1. You type your Zimmer's https address, unless the build already carries one. Adding a second
   deployment from the switcher starts here too, under that deployment's own Keychain items.
2. The system sign-in sheet opens `/oauth/authorize` with a PKCE challenge. Zimmer's
   [web sign-in](/auth/web-sign-in/) does the rest, as it does in a browser: Google, restricted to
   the deployment's domain, then the second factor. Zimmer then shows a consent screen for
   "Zimmer for iOS". It asks for a [connection level](/auth/mcp-authorization-server/#relay-only-or-acts-on-my-behalf) like every
   other OAuth connection. Both levels reach the same API, with one exception. **Acts on my behalf**
   records what you send from the app (follow-ups, Quick Router prompts) as your message, the way it
   does for an assistant, and is the only level that may answer an MCP server's prompt (an
   elicitation), because an answer approves or refuses what that server does next. **Relay only**
   records nothing, and may read a prompt but not answer it.
3. Approving sends the sheet to `com.tadasant.zimmer:/oauth/callback` with a 60-second code. The app
   redeems it at `/oauth/token` on the app origin with the verifier only it holds.
4. The access and refresh tokens go into the Keychain (`AfterFirstUnlockThisDeviceOnly`). The app
   refreshes the access token before it expires and calls
   [the REST API](/extend/rest-api/#the-ios-apps-bearer-token) with it.

No Google credential and no API key ever reaches the phone. The connection is listed on
**Settings → API keys** with every other OAuth connection — and in the app, under *Settings → API
keys & connections*, marked *This phone* — and revoking it from either signs the phone out on its
next request. Signing out in the app revokes it too.

Only the token endpoint signs the app out. The app returns to the sign-in screen when `/oauth/token`
answers `invalid_grant` (the connection was revoked, or its refresh token expired) or
`invalid_client`. Everything else keeps the sign-in: a network error, a 5xx, or a 401 from an
endpoint that still refuses after a fresh token. That last one means the endpoint does not take the
app's token. It shows up as an error on that screen. A refresh whose answer never reached the phone
does not end the connection either; see
[refresh-token rotation](/auth/mcp-authorization-server/#tokens). A Keychain read that fails at launch,
which happens before the phone's first unlock, is retried on the next request rather than treated as
signed out.

## Ask Zimmer from a Shortcut

The app adds an **Ask Zimmer** action to Shortcuts and Siri (`StartQuickRouterIntent`, with
`ZimmerShortcuts` offering it as "Ask Zimmer" with no setup). It takes the words as **Request** and
starts a Quick Router session from them through `POST /api/v1/quick_router`, the same route the app's
own Quick Router uses. It runs in the background and does not open the app. On a locked phone it
asks for Face ID, Touch ID or the passcode first (`authenticationPolicy = .requiresAuthentication`):
the app's tokens are readable while the phone is locked, and the server records the words as the
owner's own message, so nobody else can start a session by speaking to a locked phone. It returns a **Zimmer
Session** that has a *Session ID* and a *URL*, so the next action can show it in a notification or
open it. Turn on **Spoken** when the words were dictated. The request then carries
`X-Zimmer-Input-Modality: voice_dictation`, so the agent allows for transcription slips. The
intended setup on the Action Button is: dictate (a dictation app's transcript, or *Dictate Text*),
stop if that came back empty, *Ask Zimmer* with the transcript, then show a notification with the
result.

It uses the deployment in front, through the same connection the app's screens use: the same
sign-in and app-host edge credential, with no second copy of either. A Shortcut has no screen for
the edge's sign-in sheet, and the sheet is refused unless Zimmer is on the phone's screen, so a
refusal is the answer. If the app has never signed in, or the edge refuses the stored Cloudflare Access credential
(expired, missing, or redirected to the Access login), or the Zimmer sign-in has ended or is still
refused after a refresh, Shortcuts shows the same sentence: *"Zimmer needs you to sign in again. Open
the Zimmer app, sign in, then run this shortcut again."* Opening the app renews the edge credential as
it does at every launch. Every other failure gets its own short sentence and never the raw HTTP
answer: a blank or missing request (refused before anything is sent), the server's rate limit, no network, a
timeout, a 5xx, a refusal in Zimmer's own words, a run stopped before Zimmer answered, and an
answer this build cannot read. The mapping
is `AskZimmerFailure` in ZimmerKit, tested in `AskZimmerTests`.

**A run that starts no session keeps its words.** They are written to the phone before the request goes
out (`UnsentAsks`) and forgotten once the session has started. If the run fails, or iOS ends it with no
message, the board shows them above the Quick Router bar with the reason, *Put in the box* and *Discard*.
Zimmer never sends them again by itself, because a run that got no answer may have started its session.
They belong to the deployment in front at the time, and signing out of it forgets them; with no
deployment on the phone there is nowhere to keep them. The newest 20 are kept. The run waits 20
seconds for an answer (`AskZimmer.patience`): iOS ends a background run at about 30, and Shortcuts then
shows its own error instead of Zimmer's.

A shortcut that stops before *Ask Zimmer*, such as on a blank dictation, never hands the app any words,
so there is nothing to keep.

## Push notifications

The app asks for permission after sign-in and registers the phone (`POST /api/v1/apns_devices`). It
sends the APNs token and the environment it belongs to: `sandbox` for a development or Staging build,
`production` for TestFlight. Tapping a notification opens its session. Signing out unregisters the
phone (a connection can unregister only its own phones), and revoking its connection stops its pushes
even if it never signs out.

**With several deployments**, the phone registers its one APNs token with each deployment as that
deployment comes to the front, so every deployment it is signed in to can notify it. Signing out of
one unregisters from that one only. Every push names the deployment that sent it in a `deployment`
field: the first 16 hex digits of the SHA-256 of the sending server's host
(`ApnsService.deployment_tag`, from its base URL). It is a digest so the payload, which Apple can
read, does not spell the host out; it is not a secret, since anyone who already knows a host can
compute it. Tapping a push from a deployment behind the one in front switches to it, then
opens the session. The same tag prefixes the push's thread and collapse ids, so one deployment's
"session 12 needs you" never replaces another's on the lock screen. *Settings → Notifications*
shows the registration of the deployment in front. Each deployment sends pushes only if it has an
APNs key for this app's bundle id (below).

A phone that ends up with no registration has stopped somewhere the server cannot see, so the app
says where. Settings → Notifications shows how the last attempt went under *This phone*: registered,
notifications off, APNs refused a token (the build lacks `aps-environment`, say), or the token could
not be registered with Zimmer. *Register this phone again* retries. The app also reports each failure to
`POST /api/v1/apns_devices/failure`, which logs it at WARN as
`[apns] registration failed on the phone at <declined|apns|register>`, and every request that
endpoint or the registration itself refuses to a caller that presented a credential (a 401 on the
app's token, a bad token) is a WARN under `[apns]` too; an anonymous request stays INFO.
Request lines are INFO and are not shipped to the log store, so without these a missing phone
leaves no trace. A decline is reported once, not on every launch.

The server sends the same notifications the web push does (*needs input*, a question waiting for an
answer, *finished*, *failed*, and a custom message) from `SendPushNotificationJob`, through `ApnsService`, but **the lock screen only says
what kind of thing happened**: "Zimmer — A session needs you.", "A session failed." and so on. A web
push is encrypted end to end, so the browser's push service relays ciphertext; an APNs alert is
readable by Apple. So the session's title, the summary of its last message, a failure detail and a
custom message's text never go to Apple. The push carries the session id, and tapping it opens the
session in the app, which reads it over its own authenticated connection. That is one HTTP/2 request per
phone to Apple, authenticated with an ES256 provider token signed by the APNs key. The key is
`APNS_AUTH_KEY_P8`, `APNS_KEY_ID` and `APNS_TEAM_ID` in the secret chain. **Until all three are set, it
sends nothing and logs why.** A token Apple reports dead is disabled with Apple's reason, and an APNs
failure never affects the web push or the notification record. Registered phones, and why one went
quiet, are listed at `/supervisor/apns_devices`.

**What Apple answers is recorded**, one `apns_delivery_statuses` row per APNs environment: the last
accepted push, the last refusal with its reason, and the refusals since the last acceptance. The rows
are at `/supervisor/apns_delivery_statuses`.

- When Apple refuses the provider token (`InvalidProviderToken`, `ExpiredProviderToken`,
  `BadEnvironmentKeyIdInToken`), the fault is
  this deployment's own credentials or clock and every phone in that environment fails alike. That is an
  ERROR naming what to check, so it pages. It is logged once per streak: not again, from any job or
  process, until Apple accepts a push to that environment. Correcting the credentials ends the streak only
  once a push is accepted.
- Any other refusal is a WARN, and shows in the report below.
- A dead device token is neither. It is about one phone, and is kept on that phone's row.

The *iPhone Push* card on `/health`, `push_health` in `GET /api/v1/health`, and the *iPhone push* line of
`get_system_health` show all of it, with whether push is configured. It does not change the overall status.
`send_push_notification` and `POST /api/v1/notifications/push` answer as soon as the push is queued, so
neither can say whether that push is accepted. Both say how the pushes before it fared, so a caller who
needs a person can use another route. An environment with no phone left to push to is ignored there.
Whether push is configured is what the last push found, so that a report never waits on the secret
store: a key placed or corrected shows from the next push, and until one has recorded it, it reads *not known*.
While push is [turned off for the deployment](/operate/reaching-the-operator/), nothing is sent to
Apple, and those three say so.
A push that gets no answer from Apple (a timeout, a refused connection) is only a WARN in the log.

The build signs in the `aps-environment` entitlement only when the `testflight` environment's
`ZIMMER_IOS_PUSH_ENABLED` variable is `1`. Set it once Push Notifications is ticked on the App ID.

## CarPlay

Zimmer's CarPlay scene is a **voice-based conversational app**, Apple's category for apps whose
primary way in is talking (`com.apple.developer.carplay-voice-based-conversation`, iOS 26.4+). None of
the other categories fit: Zimmer isn't audio, navigation, messaging, or a driving task. The design,
and why each choice was made, is [`ios/CARPLAY_DESIGN.md`](https://github.com/tadasant/zimmer/blob/main/ios/CARPLAY_DESIGN.md).

**Radically simple: open, talk, mute, end.** The car has two screens, and one panel, behind the call screen's gear and the home's Voice settings tile. When the phone connects it
shows **Continue conversation** and **New conversation**, with **Voice settings** after them, and says nothing. One tap on
either starts [Live Mode](/sessions/live/) with voice on, on the same call as the phone's, so a call
started at the desk carries on in the car. Continue calls the open conversation. New ends it and
calls a fresh one, with no confirmation, because the ended conversation stays readable on the
phone. With nothing open there is only New (and Voice settings): an ended conversation can't take a call. If you tap
Continue and the conversation has ended on the phone since the tiles were drawn, you hear the falling
notes, no call starts, and the tiles come down to New. While the call runs the screen is the voice control
template. Its picture and title follow the call (Connecting…, Listening, Hearing you, Replying),
or say **Muted** while the microphone is off. Its two buttons are **Mute** and **End**. While you are
talking and turn detection has not decided you finished, the screen says **Hearing you** and Mute
becomes **Send now**: one tap ends your turn, sends what you said and asks for the reply, whichever
turn detection is on. It is never there while Zimmer replies, muted, or with nothing heard, and a
tap after the turn ended anyway sends nothing ([Send now](https://github.com/tadasant/zimmer/blob/main/ios/CARPLAY_DESIGN.md#send-now)). A call
already running when the car connects is shown at once. There are no tabs, counts, session cards or
per-session buttons. Going back to an earlier conversation is done by saying so: the call stays on
that one screen, reads Connecting… while it reconnects, and the model says where it picked up
([Going back to a conversation](/sessions/live/#going-back-to-a-conversation)). Hanging up is done
by saying so too: "hang up" or "stop listening" ends the call once the model has said it is hanging up,
with the hung-up cue, and counts as End, so nothing retries and the tiles come back with Continue
([Hanging up by voice](/sessions/live/#hanging-up-by-voice)). With
[standby](/sessions/live/#standby), the car holds a connection ready for Continue and one for New while
it is connected, so a tap is usually talking as soon as the microphone is open. Nothing is heard or shown
until you tap. The phone does the same while Live is on screen on a conversation with voice on. On GPT-Live
a held connection bills, so none is held until the Live setting *Paid standby cap per day* is above 0.
A tap goes straight to the call screen either way.

**Unplug with a call up and the phone goes to it.** The call carries on, and the phone lands on its
Live thread, with Mute and Hang up, about three seconds later if the app is open, or the next time it
comes to the front while the call is still up. The wait is for a bad cable or a Bluetooth blip: if
the car comes back inside it, the phone stays where it was and the call goes back to the car. A call
that has ended by then, one the gear ended, or one that was only retrying, leaves the phone alone.
Nothing is closed to get there. With a sheet, a dialog, the keyboard or another Live thread open, it
waits until they are gone, so nothing you were typing is lost. Opening a session or a link, or closing
Live, cancels it.
It needs no touch and makes no sound, and it changes nothing about the call.

**The gear is the way out when a call has stopped working.** A call the live model has mis-tuned
cannot be asked to fix itself, so the call screen has a gear, and behind it the voice settings, by
touch: **Reset to defaults**, then the reply length cap, turn detection, Listening, noise reduction
and speaking speed. These are the same [Live settings](/sessions/live/#live-settings) the live model
changes when you ask it, so what voice left is what you see. Only what a call would act on is
shown: the speech threshold and the pause appear under Silence turn detection and eagerness under
Semantic, because OpenAI is sent nothing else. Listening is marked *Phone only*: a call that has been
on the car answers everything until it hangs up, so it reaches calls started on the phone. Reset
clears all of those, hidden ones too, and leaves the models, the voice, reasoning effort,
transcription, Call telemetry and the guidance alone.

The gear ends the call, because CarPlay allows recording only on the call screen, so a reply in
progress is cut off. *Back to the call* calls the same conversation again, and every change takes
effect on that call, Listening apart.

**The same voice settings are on the car's home, before any call.** A **Voice settings** tile sits
after the Live tiles at rest and once the car has given up, so you can look before calling, or when
a call will not connect at all. It opens the same panel with **Done** at its head: no call ends and
none comes back, and a change takes effect on the next call. It is not there while a call is up,
connecting or retrying, when the call screen can go up at any moment. The guidance, the models and
the voice are not in the car, which has no text field; on the phone they are under **Settings →
Live settings**, reachable from the session board's gear without entering Live Mode, as well as from
the gear inside Live.

**One thread, one voice.** Everything you say to Zimmer in the car goes through that one Live Mode
conversation, over the OpenAI Realtime call. Live Mode delegates to sessions itself: it checks on
them, passes your answers on, merges, restarts, archives, starts work and follows up through
Zimmer's MCP surface, confirming anything consequential first. The car has no other voice: no
system speech, no read-aloud, no spoken confirmations. The car answers every line: a call from
CarPlay is built as [Listening](/sessions/live/#listening-which-lines-get-an-answer) Always,
whatever the setting says, so nothing you say there is dropped without a sound.

**When Live Mode can't connect, the tile says so, and you hear it.** A call that isn't up in 15
seconds gives up. The button reads *Live Mode unavailable, retrying…* and the car tries again after
2, 5 and 15 seconds, with the falling notes the first time and again when it stops. Once the retries
are spent, or 30 seconds have gone since you tapped or the call dropped, it reads *Live Mode
unavailable. Tap to retry*. Ending the call ends the retries.

**A failure no retry can fix is not retried.** When OpenAI refuses a Realtime call because its account is
out of credits (a Realtime `error` with `insufficient_quota`, `credit_balance_exhausted` or a billing
limit), it closes the socket straight after, and on its own that close only says "Socket is not
connected". The app reads the error instead (`LiveBlock`). The call ends at once with that reason,
which the phone shows. The car does not retry: its tile reads *OpenAI is out of credits*, beside
Voice settings, until you tap it to try once more. Other errors are retried as above. The GPT-Live
engine does not read the refusal yet ([limitations](/limitations/#out-of-credits-on-gpt-live-is-retried-as-a-drop)).

**A dropped call is noticed.** A socket error ends the call straight away. A socket that just goes
quiet is pinged, and a call that has had a pong and then hears nothing for 20 seconds has dropped. In
the car the retries above start a new call on the same conversation. On the phone the falling notes
play and the screen says what happened. The Realtime session can't be picked up again: it ends with
its connection.

**You can hear what the call is doing.** The call makes short sounds besides Zimmer's voice, on
the phone and in the car alike (`LiveCue`, synthesized in ZimmerKit). They are made to be heard over
road and engine noise on car audio: near the level of Zimmer's voice, and above 430 Hz, clear of
the low band where a car's noise is loudest, except Failed and Ended, which stay low and carry their
octave instead. They are also mellow, because you hear them for hours: each note fades in over
about 30 ms rather than snapping on, nothing is pitched above G5 (784 Hz), the thinking and working
sounds are pure sine pulses around C5, and little of any cue's energy is in the piercing range
above 1.5 kHz. The rules for changing one, and a checklist for listening in a car,
are in `ios/LIVE_CUES.md`. The
browser's call dock plays the same events with an older set: quieter, brighter and snapping on,
without Pressed ([Voice](/sessions/live/#voice)).

| Sound | When | What it tells you |
| --- | --- | --- |
| **Pressed**: two quick, level notes | The moment you press Talk (in the car) or start a call, before Zimmer is even asked for the conversation. Not when New ends a running call: you hear Ended instead | The press registered and a call is coming. Level, not rising, so it can't pass for Connected |
| **Connected**: two rising notes | Once, when the call is up | Zimmer is listening |
| **Heard**: one short note | Once you have been quiet for a second and a half (`LiveCue.settle`), or that long after Zimmer says it will answer when Listening is gated | You were heard and Zimmer is on it. An answer that starts sooner gets none, and so does a pause you talk on from |
| **Thinking**: a soft, low pulse every 1.2 seconds | From two and a half seconds after you stop talking (a second after Heard) until the reply, with no tool running | The model is working on an answer. Gives up after 45 seconds (`cue.thinking_timeout`) and plays Failed |
| **Working**: a pair of notes every 2.5 seconds, lower and longer than the thinking pulse | For as long as a tool runs | Zimmer is doing something, however long it takes. When the last tool ends, back to the thinking pulse |
| **Failed**: two low notes falling | A tool failed, a reply failed or was cut short, an error ended the wait, or a loop gave up | What you asked for did not happen. Once a turn |
| **Ended**: one low note | You hung up | The call is over |
| **Disconnected**: the connected notes falling | The call dropped | You did not end it |

Every cue except Pressed (a fifth of a second, before the call exists) stops the moment you talk
or a reply starts, nothing starts while you are talking, and a
cue due while the reply is still playing waits for it to finish. A successful tool has no sound of its own: the next thing you hear is
the answer. If you talk over a running tool, the working cue comes back once you have been quiet for
the settle time.

**A pause is not the end of your turn.** Turn detection ends a turn on a pause of half a second or
less, so anything that answers you stopping — Heard, the thinking or working loop coming back, a
Failed held while you talked — waits out `LiveCue.settle` (1.5 s) first. Talk again inside it and
the cue is dropped before it sounds: you hear nothing, and the microphone is never closed on you.
The model can still start on an answer in that time; only the sound waits. Work the model commits
to — a tool or a GPT-Live delegation starting — is not a pause, and its working loop does not
wait. The rule is `LiveCueDirector`'s, so it is the same on Realtime and on GPT-Live, on the
phone, in the car and in the browser.

The cues play through the same voice-processing engine as the reply, so the echo canceller hears
them as the phone's own output. While one sounds, the microphone is sent to OpenAI as silence
(`LiveCueGate`), held open for the route's latency as well, so turn detection never takes a cue
for speech. Between sounds the microphone is open, so you can still talk over a slow answer. The
first moment of a word spoken right on a cue can be lost to that silence.

On the `gpt_live_claude` engine the same cues follow GPT-Live's events (`GptLiveConductor` gives the
same signals `RealtimeConductor` does). GPT-Live reports no speech boundaries, so the call reads them
off its transcripts: your transcript arriving is you talking, and its going quiet for 0.6 s
(`heardIdle`) with no answer begun is Heard, then Thinking. Each delegation to Claude counts as a
running tool, so Working sounds for as long as Claude works, and comes back after any "one moment"
GPT-Live says over the wait. When Claude answers, Thinking runs until GPT-Live starts saying it. A
delegation Zimmer could not answer plays Failed. Thinking with nothing said for 8 s
(`answerGrace`) goes back to listening without Failed: GPT-Live chose not to answer.

On this engine libwebrtc has no audio of its own. It is given `LiveWebRTCAudioDevice`, so the
call's one voice-processing engine hands it the microphone and plays GPT-Live's voice on the same
mixer as the cues (`LiveAudioPlan.gptLive`). Apple's voice processing turns down every sound outside
its own audio unit, and the cues are inside it, beside the voice, so the echo canceller hears both.
A stalled microphone is covered with silence into libwebrtc, as below. There is no
microphone gate on this engine: with no speech events, a silenced microphone would cut words out of
what GPT-Live hears. Each run of your transcript is logged as `gpt_live.input_transcript`, which says
whether it arrived while you spoke (`streamed`), since Heard depends on that
([limitations](/limitations/#gpt-live-on-the-phone-has-not-been-heard-on-a-device)).

**A turn always ends.** OpenAI's turn detection measures silence in the audio it is sent, not in
wall-clock time. A microphone that stops delivering mid-sentence (an interruption that never says
it ended, a route the engine did not come back from) would leave the turn open forever, and the
call would sit on Listening and never answer. The call watches for that (`MicWatchdog`). After
300 ms with no microphone audio it sends silence in its place, so the turn ends, and it asks the
audio engine to restart, unless an interruption (a phone call, Siri) is still under way, in which
case the call waits for it to end. Each stall is logged.

**A lost microphone is said.** After 2 seconds the car's call screen goes back to Connecting…, the
phone says *Waiting for the microphone…*, and the falling notes play if the audio is still the app's.
The rising notes play when it comes back. A microphone that stopped on its own gets 20 seconds and
an interruption gets 90, and then the call ends the way a drop does.

**Every call is logged, for triage afterwards.** The app records each step of a Live voice call,
from the phone or the car, and sends the log to Zimmer in batches (`LiveTelemetry`,
`POST /api/v1/live/telemetry`). Zimmer puts each event on the shipped log stream as an `ios.live`
record ([observability](/operate/observability/#the-ios-apps-call-log)). The log covers:

- the call starting, its secret, connecting, hand-overs between phone and car, and ending, with
  the reason and how long it ran. A call the app died in gets its end on the next launch, with
  `reason=abandoned`;
- the microphone permission, the audio session (category, mode, options, rate, route), route
  changes, interruptions, and the engine starting, restarting or failing;
- turn detection as OpenAI applied it, speech starting and stopping, and the time from the end of
  speech to the reply and to its first audio;
- each response's outcome and how much audio it held (`response.done`'s `audio_ms`, which set
  against its `duration_ms` shows how far generation ran ahead of playback), each tool call's name
  and time, Listening's verdict on a line, and every error;
- each time you talk over a reply: how much audio it had and where you cut in (`reply.interrupted`,
  `audio_ms` and `heard_ms`), and OpenAI accepting the cut (`reply.truncated`);
- every state change, mute, cue, microphone stall and CarPlay screen change.

It never carries what was said: a transcript line is logged by its length. How much is logged is
the [Live setting](/sessions/live/#live-settings) **Call telemetry**, `debug` (everything) by default.
The batches leave off the main thread: within 15 seconds of an event, at
once when 40 are waiting, when a call ends, and when the app goes to the background. Nothing is
logged per audio buffer. CarPlay's taps and retries outside a call carry no `call_id`; read them
by time beside the call.

A call from the car is tagged `carplay` ([turn sources](/sessions/turn-sources/)). The car's Live
call is the phone's `LiveCall`, but every request it makes from the car says `carplay`
(`LiveAPI.live(from:)`), so the conversation records the car as its client, the live model is told
the person is driving, and its delegations are tagged `carplay · live_voice`. A call the phone
started is handed to the car when the car connects or a tile picks it up, and back to the phone when
the car disconnects (`LiveHandover` decides when the phone's screen follows). The audio session is
held only while the call runs, and the microphone opens only for the call.

**What keeps it from crashing, and the tests that hold it.** Every iOS pull request runs the
**CarPlay drill** (`ios_carplay`). Zimmer is opened in the iOS Simulator's CarPlay window and driven
by XCUITest:
- it opens on Continue, New and Voice settings; Voice settings opens the panel with no call, and Done goes back to the tiles;
- Continue is one tap to the call screen;
- the car is unplugged with a call up, by the Simulator's own menu, and the phone lands on the call;
  plugged back in, the call is on the car again;
- the gear is on the call screen, and the panel behind it (opened by the fixture running the gear's
  action) shows a cap a voice call set, offers the speech threshold only under Silence, resets to
  the defaults, and calls the conversation again;
- a call that cannot connect (the fixture's Realtime secret points nowhere, and its microphone waits on a
  permission prompt nobody answers, with no system alert for XCUITest to dismiss) fails, retries, gives
  up with Retry and New on the home, and leaves no call screen behind;
- New is one tap to a call of its own;
- a conversation ended on the phone leaves one tile, New, and Retry starts nothing in its place.

It cannot press Mute, End or the gear: XCUITest finds them but no tap reaches them, so a press of
those is unconfirmed until someone drives it. The fixture runs the gear's own action instead, so what
is behind the gear is driven for real.

When a tap in the drill changes nothing, the job log says how far it got: `ios/bin/ui-test` prints the
app's and CarPlay's logs in time order, and keeps CarPlay's as `carplay-host-log.txt` with the run.
The drill taps again, up to three times, only when Zimmer's own record of the car
(`carplay-drill-record.txt`, written by `CarPlayDrillRecord`, compiled under `DEBUG`) shows it ran no handler and
redrew nothing after the tap. Zimmer's icon on the car's home screen is tapped again on the same terms,
when the record shows the car never connected. A tap Zimmer heard and did nothing about fails. The phone's Live screen
writes each move of its path to the same record (`live path [old] -> [new]`, and to the app log under
the `live` category), so the drill's Back on the phone is made again only when Live never went to its
list, and a list covered again by a thread fails with the moves as evidence. A thread that is replaced
(New conversation, its call moving, or its conversation ending) is replaced in place, with no push: a
Back made while a push is still finishing can be dropped (see Known limitations).

Zimmer must still be running after every step, and any crash report fails the job. The rules under
it are in ZimmerKit and tested on Linux and macOS (`CarPlayTests`, `LiveCallScreenTests`):

- The call screen is built once per call. It goes up when the call starts and comes down when it
  ends, and it is never rebuilt. Each change goes through `CarPlayNavigator`, one at a time.
  CarPlay presents one modal at a time and refuses a change made mid-animation, and a refused
  change with no completion handler is an exception, so it crashes the app. The tests drive the
  navigator against a strict fake that refuses exactly what CarPlay does.
- CarPlay's `presentedTemplate` hands back a stand-in rather than the template that was presented,
  so the navigator tracks what it presented itself. When it compared the two by identity, the call
  screen stayed up after the car gave up.
- The scene calls `CPInterfaceController` only from `CarPlayInterface.swift`, and only through the
  async forms, which always give CarPlay a completion. A source guard fails the build on any other
  call.
- The call screen has five states (`LiveCallScreen`), because CarPlay keeps the first five a voice
  control template is given: whose turn it is (connecting, listening, hearing you, replying) and
  Muted. Hearing you is the one with Send now in Mute's place; Replying is speaking and working
  together, which the driver tells apart by ear.
- Source guards fail the build on:
  - any system speech (`AVSpeechSynthesizer`) anywhere in the app;
  - any direct follow-up, merge, restart or archive from the CarPlay scene;
  - any template but the grid and the call screen.
- The Live call's audio engine has one owner at a time, so a route change (the car connecting or
  disconnecting) can't reconfigure it on one thread while a hang-up stops it on another. The calls
  that can block run on one serial queue and never on the main thread, so a stuck engine can't stop
  the call timing out or End working. Its microphone tap takes the input's own format, so a route that changes the hardware rate can't
  install a mismatched tap.

Apple granted the entitlement as a managed capability, and it is enabled on the App ID. It lives
in `App/Zimmer/CarPlay.entitlements`, which `testflight` signs into every TestFlight build. The
archive is signed ad hoc so it carries the key into export. `check` fails if the archived app lacks
it, and `upload` fails afterwards if export's summary shows it was dropped. To use it, the phone needs iOS 26.4 or later; add Zimmer under Settings → General
→ CarPlay → your car → Customize if it isn't on the car's home screen.

## How it is built and shipped

| Check | Where it runs | What it proves |
| --- | --- | --- |
| `ios/bin/ci-swift` | `ios_swift_linux` (GitHub-hosted `ubuntu-24.04`, with the toolchain `ios/bin/install-swift-toolchain` pins) and `ios` (macOS) | The `ZimmerKit` logic: sign-in protocol, token refresh, edge-refusal handling, list ordering |
| `ios/bin/build-app` | By hand; in `ios_smoke`, `ios/bin/ui-test` builds the same app (Staging is Debug plus its environment) for the simulator it runs on | The app compiles and links for the simulator |
| `ios/bin/testflight check` | `ios` | An ad hoc signed Release archive is uploadable in shape (bundle keys, icon, privacy manifest, the iOS 27 SDK or later — ITMS-90725 — and a purpose string for every protected API any binary in the bundle references — ITMS-90683) and its signature carries the admitted entitlements (CarPlay) |
| `ios/bin/ui-test --smoke` | `ios_smoke` (GitHub-hosted `macos-26`: [a booted simulator overloads the `xcode-27` image](/limitations/#the-ui-tests-run-on-ios-26-and-testflight-ships-an-ios-27-sdk-build)), on every pull request | The app builds for the simulator, launches against its debug fixture, reports the server it was built with, and starts a session from a sentence in the Quick Router bar and opens it. Every class in a UI test file the pull request changed runs too, whole, so a pull request touching several can take most of the job's 120 minutes. A job [cut off there](/limitations/#a-job-cut-off-at-its-time-budget-is-never-alerted-on) fails `all-checks-pass` with no test failed |
| `ios/bin/ui-test --carplay --only CarPlayDrillUITests` | `ios_carplay` (GitHub-hosted `macos-26`: Xcode 27 has no Simulator app), on every pull request, and the `carplay` job of `ios-ui-tests.yml` | Zimmer opens in the iOS Simulator's CarPlay window (a build signed ad hoc with the CarPlay entitlement; the window opened from the Simulator's I/O menu) and is driven through the car app: Continue, New and Voice settings, the panel opened from the home before any call; a true disconnect with a call up, the phone landing on it, and the reconnect; the gear, the voice settings and Reset to defaults; a Live call that cannot connect, its retries, giving up with no call screen left behind; New; and nothing to continue once the conversation has ended on the phone (Mute, End and the gear cannot be pressed by XCUITest). Any crash fails it; the artifact keeps the CarPlay window's screenshots |
| `ios/bin/ui-test --only <classes>` | `ios-ui-tests.yml`, on push to `main` and on dispatch, as four shards, two at a time, and the CarPlay drill | Every UI test, a quarter of the classes per shard, and on the `photos` shard a photograph of every key screen in both appearances, kept as the `ios-ui-test-<configuration>-<shard>` artifacts (only the CarPlay drill's when the run is pointed at a real server) with the app's crash reports in `crashes/` and their crashed threads printed in the job's log |
| `python3 -m unittest discover -s ios/tools` | `ios` | The export retry in `ios/tools/app_store_connect.py`: which failures are retried, that every other failure keeps xcodebuild's exit code, and that a build App Store Connect already has is never uploaded again. Also the universal-link hosts `ios/bin/testflight` writes into the entitlements, and the values it refuses |
| `ios/bin/testflight upload` | `testflight.yml`, on push to `main` | Signs in Apple's cloud at export, uploads, checks export signed the entitlements in, and waits for processing |

The full UI suite does not gate pull requests. It is some 110 tests driven one at a time plus some 90
photographs — well over an hour on one runner, which is why it runs as four shards and the CarPlay drill, on five simulators,
after the merge, and too long to gate every iOS pull request on either way. A UI test that the smoke
run does not cover is therefore first run on `main`, where a red shard alerts like any other failure.
The shards run two at a time, so the full run takes over an hour. GitHub gives the whole account five
macOS runners, and four shards at once kept every pull request waiting for one. For the same reason
`ios_smoke` and `ios_carplay` run on pull requests only: on `main` the full run includes both.
To get the whole run and the screenshots for a branch before it merges, dispatch it:
`gh workflow run ios-ui-tests.yml --ref <branch>`.

A UI test never asserts on a toast's own element. A toast is on screen for 2.5 seconds, an action's
`tap()` returns only once the app's animations settle, and a predicate is first read a second after
that, so on a loaded simulator the toast can be gone before the test looks. The fixture keeps every
toast in `ToastLog`, as the accessibility value of a `toast.log` element, and `waitForToast` reads it
from there. Outside the fixture nothing is kept.

The iOS jobs run only when `ios/**` or one of the three workflows changes. The `ios-changes` job
decides, and when it cannot tell it builds anyway. All of them are in `all-checks-pass`. The macOS
runner is GitHub-hosted, which costs nothing on a public repository.

`testflight.yml` is fenced the way Motet's is. Its only triggers are a push to `main` and a dispatch;
it refuses any other ref or repository; the App Store Connect key is a secret of the `testflight`
*environment*, behind a `main`-only branch policy; and it runs on an ephemeral hosted runner. Until
that environment has its key, the run says so in a notice and skips the upload, staying green.

The export is retried only on errors App Store Connect gives transiently, such as "Error
Downloading App Information", which failed [run 40583015112](https://github.com/tadasant/zimmer/actions/runs/40583015112)
once and was gone on the re-run. There are at most three attempts, with backoff. Before each retry
the helper asks App Store Connect whether it already has the build and stops if it does. It treats
a "Redundant Binary Upload" answer on a retry as the earlier attempt having landed, because App
Store Connect lists a new build only after a delay. Either way a build number is never uploaded
twice. A listed build uploaded before this export began is an earlier run's, and fails the run as a
collision. When the export is not repeated, nothing checks what it signed in, so the run warns.
Every other failure (signing, the key, an agreement, a build-number collision) fails the run on the
first attempt and alerts as before. So does a transient error still there after the third attempt.

## What a human does, once

[`ios/README.md`](https://github.com/tadasant/zimmer/blob/main/ios/README.md#what-a-human-does-once)
has the full list: register the App ID `com.tadasant.zimmer`, create the App Store Connect record,
create or reuse the Admin API key, and create the `testflight` environment with its secrets and the
`APPLE_TEAM_ID`, `ZIMMER_IOS_WEB_BASE_URL` and `ZIMMER_IOS_API_BASE_URL` variables. On the server,
set `ZIMMER_NATIVE_ACCESS_AUD` to the app host's Access audience tag. For
[universal links](#deployments), tick Associated Domains on the App ID, set the
`ZIMMER_IOS_UNIVERSAL_LINKS_ENABLED` variable to `1`, and set `ZIMMER_IOS_APPLE_TEAM_ID` on the
server. `ZIMMER_IOS_EXTRA_UNIVERSAL_LINK_HOSTS` optionally names other deployments' hosts. Both Kamal configs read `ZIMMER_NATIVE_ACCESS_AUD` and `ZIMMER_IOS_APPLE_TEAM_ID` from the
deploy's environment: `deploy-staging.yml` forwards the repository variables of the same names, and
production's deploy workflow has to forward them the same way.
