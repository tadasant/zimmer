---
title: Removing text from sessions
description: How to permanently take a sensitive value out of everything Zimmer keeps for chosen sessions, from the web page or over MCP, and what it cannot reach.
---

An agent can read a document that holds something you did not want stored, and from then on it is in
the session's transcript. **Settings → Remove text from sessions** (`/text_removals`) takes it out
of the sessions you choose and leaves `[TEXT REMOVED]` where it was. The rest of the transcript
stays as it is.

It cannot be undone. If the text is a credential or a card, replace that as well: whatever read it
before the removal still has it.

This is separate from two things with similar names. The [transcript
redactor](/limitations/#transcript-redaction-is-defense-in-depth-not-a-guarantee) masks credentials
Zimmer knows about as they come in. [Purging](/operate/background-jobs/#purging-and-restoring) moves
whole old transcripts to object storage.

## From the web page

1. List the session numbers, up to 25.
2. Say what to remove:
   - **This text.** Type the value. It is found with or without spaces and dashes, in any case, and
     however it was escaped inside JSON.
   - **Every value of a kind.** Payment card numbers (the network's length and check digit have to
     fit) or US Social Security numbers.
   - **Whatever comes after a label**, such as `gate code:`. You say how much to take: a run of
     digits, a number with spaces, a word, or the rest of the line. A transcript line number limits
     where the value is read from.
   For a label, the preview says how many characters followed it. Check that: a word stops at a
   quote or an angle bracket, so a password with one in it would be taken only in part.
   - **Whole events**, by where they are. See [below](#removing-a-whole-event).
3. Press **Preview**. You get a count and the places for each session, and never the text. Nothing
   has changed yet.
4. Press **Remove**. The page shows the result when the job is done.

**Short values need a label, or a place.** `731` is in almost every transcript. With a label it is
removed only where it directly follows that label. Without one, the preview lists the transcript events
it is in (what each is, when, and how long), and you tick the ones to remove. Matches of
short text inside encoded images and files are left out: they are chance, and changing them would
break the file. A value found by its label that has nine or more letters and
digits is removed wherever it appears in the chosen sessions.

A value that long is also removed where it touches other letters, so removing a nine-letter word
changes longer words that contain it.

The preview is good for an hour. A session that changed so much that the text is no longer where the
preview found it is skipped, and the result says to preview again.

The list of events is on every preview, so you can always narrow a removal to the places you choose.

## Removing a whole event

Some text has no shape to search for: the last digits of a number, a date and a code in a sentence, or
half a value an agent typed as a search pattern. Name the event instead.

| Write | To remove |
| --- | --- |
| `101:57` | Event 57 of session 101 |
| `101:57.0` | Only its first block |
| `101:57-60` | Four events |
| `101:toolu_abc` | That tool call and its result |
| `101/a1b2:3` | Event 3 of subagent `a1b2` |

The event loses everything it said. Its place in the conversation, its ids and its time stay, so the
session still reads and resumes.

Claude Code logs the same block more than once: a tool result again as `toolUseResult` and `mcpMeta`, a
tool call's input again as `wireToolInputs`, a prompt again in `last-prompt` and `queue-operation`
records, and any block again in an `api-request-blob` record. Every one of those is blanked with the
event, matched by tool call id, thinking signature, or being the same text from start to end. A
`tool-results/` file the result was written out to is emptied too.

Elsewhere in the session, the same text goes where it is a whole stored value (the session's prompt, a
queued message), and text of 40 or more characters also where it is part of one, such as a log line.
That includes another event
that said exactly the same, such as a second read of the same page. When what the event said is common
("file updated"), untick the box that says so, or pass `copies: false` over MCP: then only the event and
the runtime's own copies of it go. The preview lists every event that would change.

A tool call and its result are two events. `101:57` removes one of them; `101:toolu_abc` removes both.

**Event numbers and file lines.** An event is one line of the stored transcript, counted from 0, and is
the number `get_session` shows. In the runtime's file on disk, event N is normally line N + 1, so
`sed -n '58p'` prints event 57. The two can differ when Zimmer joined an earlier conversation in front
of the file (Codex after a restart, or a Claude Code conversation that was given a new id). A removal
does not depend on it: it finds the record in each file by its own id.

## Over MCP

`remove_session_text` does the same: `preview`, `confirm`, then `status`. It is in the
opt-in `text_removals` tool group, which the `zimmer-text-removals` catalog entry names and no agent
root carries by default.

It does not accept the text itself. A tool argument is written into the calling session's own
transcript, so an agent naming the value would store it again. It takes a `pattern`, an `after` label
(with `take`, and optionally `at_session_id` and `at_line`), or `events`. `list_events` says what the
events of a session are between two times or numbers, without what they say, so an agent can find one
without reading the text into its own transcript.

```json
{ "action": "preview", "session_ids": [101, 102], "pattern": "payment_card" }
{ "action": "preview", "session_ids": [101, 102], "after": "gate code:", "take": "digits" }
{ "action": "list_events", "session_ids": [101], "from_time": "2026-01-31T09:00:00Z", "to_time": "2026-01-31T09:05:00Z" }
{ "action": "preview", "events": ["101:57", "101:toolu_abc", "101/a1b2:3"] }
{ "action": "confirm", "removal_id": 7, "expected_count": 12 }
{ "action": "status", "removal_id": 7 }
```

`expected_count` is the total the preview gave. A confirm with any other number is refused.

## What it covers

For each session you list:

- the transcript in Postgres, and each subagent's;
- the runtime's own transcript files, with the subagent transcripts and spilled tool results beside
  them, and every Codex rollout run in the session's clone;
- the prompt, title, goal, notes, metadata and queued messages;
- logs, human messages, elicitations, status summaries, session events, outcome analyses, cycle time
  analyses, workflow inputs, the Live Mode result addressed to the session, and browser tabs and tool
  calls;
- prompts kept in finished background jobs;
- the MCP server logs, the runtime's captured output, its state directory, the scratch directory and
  attached text files.

When text inside a signed reasoning block changes, the whole block is replaced. The provider would
refuse the edited block on resume, and its signature carries the original in encrypted form.

## What it cannot reach

- **Database backups and point-in-time recovery**, until they age out. Postgres also keeps the old
  row versions until vacuum reuses the space.
- **The model provider's records** of the conversation, and reasoning it returned encrypted.
- **Transcripts already copied to object storage.** Zimmer's key there may not delete. The result
  lists the `gs://` objects made from these sessions before the removal, for you to delete in the
  bucket.
- **The session's git clone and home directory**, and anything it pushed, posted or sent elsewhere.
  That includes messages to other sessions, gate decisions, root data, triggers, and what a
  Live Mode conversation was told.
- **Binary files**: images, PDFs and databases, Codex's own included. Text files that are not UTF-8
  are left alone too, and the result says so. `.git` and `node_modules` directories are skipped.
- **Live updates already broadcast** to open pages, which are kept for up to a day, and application
  logs and error reports.
- **Sessions you did not list.** The preview names forks, children and parents you left out.
- **Other mentions of a removed event.** Removing a tool result does not touch a later message that
  repeats part of it in other words. Choose that event as well.
- **The message a queued copy came from.** Choose the message itself, not its `queue-operation` or
  `last-prompt` record: choosing the message removes those, and not the other way round. A short value's
  preview lists both.
- **The command of a Codex tool call** in `codex_events.jsonl`, the log of its output. That log does not say
  which call a command belongs to. Remove the value itself if it can be named.
- **Text in a changed form**, such as base64, or a value the agent spelled out in words.
- The input of a [decision-model call](/sessions/decision-models/#the-ledger) still waiting for its challenger.
  It is dropped once the challenger answers, and after a day at most.
- The retired `category_feedback_events` table, which waits to be dropped.

A file over 128 MB, a directory with more than 4,000 files, or one Zimmer cannot open is not read in
full. The preview or the result says so.

The downloadable transcript archive is rebuilt from the changed sessions on its own, normally within
the hour.

## Why it stays removed

Zimmer rereads the runtime's transcript file on every poll, when a session is unarchived, and when it
recovers a conversation. So the file on disk is rewritten in the same step as the database, and those
paths read the cleaned file. A restore from object storage only accepts a copy that matches the
session's current digest, which no copy from before the removal does. Each session is searched again
after it is rewritten, and done again if anything came back.

Each file is replaced whole, so an interruption cannot leave one half written. A removal that a
deploy interrupts goes on from the session it had reached, and `TextRemovalSweepJob` restarts one
whose job was lost.

**A running session is skipped.** Its process holds the conversation in memory and is still writing
the file. The preview shows the session as blocked. Pause it or wait for the turn to end, then
preview again. A session whose transcript was purged to object storage has to be restored first.

If the same session later reads the same document again, it stores the text again.

## Who can run it, and the record

Anyone who can open the web UI, and any MCP connection that names the `text_removals` group. That is
the same trust as the rest of Zimmer: there are no per-person roles. An MCP connection limited to
some agent roots can only change those roots' sessions.

Every request is a row at `/supervisor/text_removals`: who previewed and confirmed it, when, which
sessions, how many places, and what was skipped. Each changed session gets a line on its timeline.

The text is never written down. The preview stores where a copy is (the place, offset and length)
and a keyed digest to check it by, the job reads the text back from there, and both are erased when
the removal ends. The job's only argument is the row's id, and an error is recorded by its class,
because a database error can quote what it was given.
