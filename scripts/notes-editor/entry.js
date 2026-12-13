// Source of vendor/javascript/notes_editor.js. See README.md for how to rebuild.
//
// A Tiptap (ProseMirror) editor whose document is markdown in and markdown out:
// session notes are stored as markdown, and agents read and write them that way,
// so the editor is only ever a view of that string.
import { Editor } from "@tiptap/core"
import StarterKit from "@tiptap/starter-kit"
import { TaskList, TaskItem } from "@tiptap/extension-list"
import { TableKit } from "@tiptap/extension-table"
import Link from "@tiptap/extension-link"
import Placeholder from "@tiptap/extension-placeholder"
import { Markdown } from "@tiptap/markdown"
import { Marked } from "marked"

// Only these schemes survive as links. Notes are written by agents, so a
// `javascript:` or `data:` href is refused rather than rendered clickable.
const SAFE_PROTOCOL = /^(https?:|mailto:|#|\/(?!\/))/i

export function isSafeHref(href) {
  return typeof href === "string" && SAFE_PROTOCOL.test(href.trim())
}

// Raw HTML in a note is shown as the characters it is, never parsed: an agent's
// `<script>` or `<img onerror>` is text on the page, the same way the server-side
// renderer (MarkdownRenderer) escapes it. Without this, @tiptap/markdown hands
// HTML to the schema's parser, which drops whatever it has no node for — so the
// text would also silently vanish from the note the first time it was edited.
// Autolinks (`<https://…>`, `<a@b.c>`) do not match: their name is not a tag name.
const INLINE_TAG = /^(?:<\/?[A-Za-z][A-Za-z0-9-]*(?:\s[^<>]*)?\/?>|<!--[\s\S]*?-->)/
const BLOCK_TAG = /^ {0,3}(?:<\/?[A-Za-z][A-Za-z0-9-]*(?:\s[^<>\n]*)?\/?>|<!--)[^\n]*(?:\n(?![ \t]*(?:\n|$))[^\n]*)*/

const htmlAsText = {
  extensions: [
    {
      name: "notesBlockHtmlAsText",
      level: "block",
      start: (src) => src.match(/(^|\n) {0,3}</)?.index,
      tokenizer(src) {
        const match = BLOCK_TAG.exec(src)
        if (!match) return undefined
        const text = match[0].trim()
        return { type: "paragraph", raw: match[0], text, tokens: [{ type: "text", raw: text, text }] }
      }
    },
    {
      name: "notesInlineHtmlAsText",
      level: "inline",
      start: (src) => src.indexOf("<"),
      tokenizer(src) {
        const match = INLINE_TAG.exec(src)
        if (!match) return undefined
        return { type: "text", raw: match[0], text: match[0] }
      }
    }
  ]
}

function notesMarked() {
  const marked = new Marked({ gfm: true })
  marked.use(htmlAsText)
  return marked
}

// A markdown link with an unsafe href is read as its text alone — the same thing
// the server-side renderer shows — rather than as a link with an emptied href,
// which a click would still follow (to the current page).
const SafeLink = Link.extend({
  parseMarkdown: (token, helpers) => {
    const content = helpers.parseInline(token.tokens || [])
    if (!isSafeHref(token.href)) return content
    return helpers.applyMark("link", content, { href: token.href, title: token.title || null })
  }
})

export function extensions({ placeholder = "" } = {}) {
  return [
    StarterKit.configure({
      link: false,
      // Underline has no markdown spelling; keeping it would let the editor
      // produce formatting the stored markdown cannot hold.
      underline: false
    }),
    SafeLink.configure({
      // A tap on a link opens it, as in Notion; the text stays editable around it.
      openOnClick: true,
      autolink: true,
      linkOnPaste: true,
      isAllowedUri: (url) => isSafeHref(url),
      HTMLAttributes: { target: "_blank", rel: "noopener noreferrer nofollow" }
    }),
    TaskList,
    TaskItem.configure({ nested: true }),
    TableKit.configure({ table: { resizable: false } }),
    Placeholder.configure({ placeholder }),
    Markdown.configure({ marked: notesMarked() })
  ]
}

// Mount an editor on `element` showing `markdown`. `onChange(markdown)` fires on
// every edit the person makes — never for the initial load — so a note nobody
// touched is never re-serialized and written back.
// The editor's markdown, without the blank lines its trailing empty paragraph
// (always present so you can click below a list or code block) serializes to.
export function markdownOf(editor) {
  return editor.getMarkdown().replace(/\s+$/, "")
}

export function createNotesEditor(element, { markdown = "", placeholder = "", onChange, editorClass = "" } = {}) {
  const editor = new Editor({
    element,
    extensions: extensions({ placeholder }),
    content: markdown,
    contentType: "markdown",
    editorProps: {
      attributes: { class: editorClass, role: "textbox", "aria-multiline": "true", "aria-label": "Session notes" }
    },
    onUpdate: ({ editor }) => {
      onChange?.(markdownOf(editor))
    }
  })
  return editor
}

// Replace the document without reporting it as an edit.
export function loadMarkdown(editor, markdown) {
  editor.commands.setContent(markdown || "", { contentType: "markdown", emitUpdate: false })
}

// A detached editor, for tests: markdown → document → markdown.
export function roundTrip(markdown) {
  const element = document.createElement("div")
  const editor = new Editor({ element, extensions: extensions(), content: markdown, contentType: "markdown" })
  const out = markdownOf(editor)
  editor.destroy()
  return out
}
