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

- Raw HTML is lexed as literal text, using marked's own HTML tokenizers to decide what counts as HTML.
- Links with unsafe schemes are read as plain text.
- Text is escaped only where it has to be (`escapeText`), not wholesale.
- Trailing blank lines are trimmed from the saved markdown.

`entry.js` replaces `encodeTextForMarkdown` on `@tiptap/markdown`'s manager instance. That is an internal method, so check it still exists whenever you bump the version. The round-trip system test fails if it does not.
