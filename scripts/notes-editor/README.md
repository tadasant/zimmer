# notes-editor bundle

Builds `vendor/javascript/notes_editor.js`, the session-notes WYSIWYG markdown editor: Tiptap 3
(ProseMirror) and `@tiptap/markdown`, bundled into one ES module that the app serves itself
(importmap pin `notes_editor`, `preload: false`). `app/javascript/controllers/markdown_editor_controller.js`
imports it on demand.

```sh
cd scripts/notes-editor
npm install
npm run build   # writes ../../vendor/javascript/notes_editor.js
```

Commit the rebuilt bundle. Versions are pinned exactly in `package.json`. Keep the `@tiptap/*`
packages on one version, and update the version comment on the pin in `config/importmap.rb`.
`test/system/session_notes_editor_test.rb` is the check that a rebuilt bundle still renders, keeps an
agent's note unchanged through the editor, keeps HTML inert, and saves markdown.

What the bundle adds on top of Tiptap is all in `entry.js`:

- Raw HTML is lexed as literal text, using marked's own HTML tokenizers to decide what counts as HTML, and saved without escapes.
- Whitespace a note needs is kept where marked would normalize it: indentation on continuation lines, blank lines above a to-do list, and code text without the newline that belongs to its closing fence.
- Links with unsafe schemes are read as plain text.
- Text is escaped only where it has to be (`escapeText`), not wholesale.
- Trailing blank lines are trimmed from the saved markdown.

`@tiptap/markdown` declares `marked` 17 and the bundle uses a newer major. `entry.js` hands it our own `marked` instance, and the `overrides` entry in `package.json` makes its fallback import resolve to the same version, so the bundle holds one copy. If npm installs a second copy under `node_modules/@tiptap/markdown`, delete that entry from `package-lock.json` and install again. Drop the override once Tiptap's own range covers the version here.

`entry.js` replaces `encodeTextForMarkdown` on `@tiptap/markdown`'s manager instance. That is an internal method, so check it still exists whenever you bump the version. The round-trip system test fails if it does not.

The whitespace overrides call marked's own tokenizers and then correct their tokens, including the last entry of `lexer.inlineQueue`. On a `marked` bump, compare the old and new bundle's `roundTrip` over a set of real markdown files: its minor releases change what a token holds.
