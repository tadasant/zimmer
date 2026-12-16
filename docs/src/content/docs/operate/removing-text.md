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
3. Press **Preview**. You get a count and the places for each session, and never the text. Nothing
   has changed yet.
4. Press **Remove**. The page shows the result when the job is done.

**Short values need a label.** `731` is in almost every transcript, so it is removed only where it
directly follows the label you give. A value found by its label that has nine or more letters and
digits is removed wherever it appears in the chosen sessions.

The preview is good for an hour. If a session changed so much that the text is no longer where the
preview found it, the removal stops and asks for a new preview.

## Over MCP

`remove_session_text` does the same in three calls: `preview`, `confirm`, `status`. It is in the
opt-in `text_removals` tool group, which the `zimmer-text-removals` catalog entry names and no agent
root carries by default.

It does not accept the text itself. A tool argument is written into the calling session's own
transcript, so an agent naming the value would store it again. It takes a `pattern`, or an `after`
label with `take`, and optionally `at_session_id` and `at_line`.

```json
{ "action": "preview", "session_ids": [101, 102], "pattern": "payment_card" }
{ "action": "preview", "session_ids": [101, 102], "after": "gate code:", "take": "digits" }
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
- logs, human messages, elicitations, status summaries, session events, outcome analyses, workflow
  inputs, Live Mode results and browser tool calls;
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
  That includes messages to other sessions, gate decisions and root data.
- **Binary files**: images, PDFs and databases, Codex's own included.
- **Live updates already broadcast** to open pages, which are kept for up to a day, and application
  logs and error reports.
- **Sessions you did not list.** The preview names forks, children and parents you left out.
- **Text in a changed form**, such as base64, or a value the agent spelled out in words.
- The retired `category_feedback_events` table, which waits to be dropped.

A file over 128 MB, or a directory with more than 4,000 files, is not read in full. The preview says
so.

The downloadable transcript archive is rebuilt from the changed sessions on its own, normally within
the hour.

## Why it stays removed

Zimmer rereads the runtime's transcript file on every poll, when a session is unarchived, and when it
recovers a conversation. So the file on disk is rewritten in the same step as the database, and those
paths read the cleaned file. A restore from object storage only accepts a copy that matches the
session's current digest, which no copy from before the removal does. Each session is searched again
after it is rewritten, and done again if anything came back.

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
