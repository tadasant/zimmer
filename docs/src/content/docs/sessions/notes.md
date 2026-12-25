---
title: Session notes
description: A session's free-text notes — stored as markdown, written by agents and people alike, and edited in the web UI as a rendered document.
---

Every session has **notes**: one free-text field, up to 50,000 characters, for whatever a person or
an agent wants to keep next to the work — a priority list, links, what is blocking. Notes are
**markdown**, and markdown is what is stored. Every door writes them through one service,
`Sessions::UpdateNotes`:

| Door | How |
| --- | --- |
| The web UI | the notes panel on a session's page and in the board's session drawer (`PATCH /sessions/:id/update_notes`) |
| MCP | `action_session` → `update_notes` with `session_notes` |
| REST | `PATCH /api/v1/sessions/:id/notes` — see [REST API](/extend/rest-api/) |

Blank clears the notes. `get_session` and the REST session payload return the stored markdown as
`session_notes`, exactly as it was written.

## The notes panel

On a session's page the notes sit in a sidebar on a wide screen, and in a drawer on a phone (the
pencil button, or **Edit notes** in the joystick menu). The board's session drawer shows the same
page, so it has the same panel.

The panel shows the notes rendered and you edit that rendered document in place, the way Notion
works. There is no separate source view. Click into it and type. Markdown shortcuts turn into
formatting as you type them:

| Type | Get |
| --- | --- |
| `# `, `## `, `### ` at the start of a line | a heading |
| `- ` or `* ` | a bulleted list (Tab nests, Shift-Tab un-nests) |
| `1. ` | a numbered list |
| `[ ] ` or `[x] ` | a to-do; click its box to tick it |
| `> ` | a quote |
| ```` ``` ```` | a code block |
| `**bold**`, `*italic*`, `` `code` ``, `~~strike~~` | that formatting, inline |

A pasted URL becomes a link. Tapping a link opens it in a new tab. Every edit saves itself after a
second and a half of quiet, and the save button saves at once. What is saved is the document
serialized back to markdown.

### What an edit does to an agent's note

The editor saves only when you change something. Opening a note, clicking into it, or selecting text
never writes it back, and undoing your way back to the note as it loaded restores it byte-for-byte.
When you do edit, the whole note is serialized again. For ordinary agent-written markdown (headings,
nested numbered and bulleted lists, task lists, links, emphasis, inline code, code blocks, quotes,
and prose with `snake_case`, `R&D` or `[draft]` in it) that is the same text that went in, including
the indentation of its paragraphs and code blocks. A character is backslash-escaped only where leaving it bare would
change what the markdown means. A browser test round-trips a realistic agent note to prove it.
A few spellings do change. They are listed in
[Limitations](/limitations/#editing-a-note-rewrites-a-few-markdown-spellings).

### Untrusted input

Notes are written by agents, so their HTML is untrusted. In both renderings, raw HTML in a note
(`<script>`, `<img onerror=…>`, `<b>`) shows as the characters it is and is never parsed. A link
with a scheme other than `http`, `https` or `mailto` (a `javascript:` or `data:` link, say) shows
as its text, not as a link. Links with no scheme (`app/models/session.rb`, `#heading`, `?q=1`) stay
links. The first rendering, before the editor loads, comes from the server's markdown
renderer, the one transcripts use. The editor then replaces it with its own document, which can
only hold the node types its schema knows.

### How it is built

The editor is [Tiptap](https://tiptap.dev) 3 (ProseMirror) with `@tiptap/markdown`. It is bundled
into one ES module, `vendor/javascript/notes_editor.js`, which the app serves itself like
SortableJS. It is pinned with `preload: false` and imported by `markdown_editor_controller.js` only
when a notes panel connects, so other pages never fetch it. It is about 170 KB gzipped. To rebuild
it, run `npm install && npm run build` in `scripts/notes-editor/`. The versions are pinned in its
`package.json`.

The controller keeps a hidden `<textarea>` as the source of truth. Every edit writes the editor's
markdown into it and fires an `input` event, so the panel's autosave (`session_notes_controller.js`)
is unchanged. If the bundle cannot load, the plain textarea is shown instead, so the notes stay
editable.
