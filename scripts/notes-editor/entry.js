// Source of vendor/javascript/notes_editor.js. See README.md for how to rebuild.
//
// A Tiptap (ProseMirror) editor whose document is markdown in and markdown out:
// session notes are stored as markdown, and agents read and write them that way,
// so the editor is only ever a view of that string.
import { Editor, Extension } from "@tiptap/core"
import StarterKit from "@tiptap/starter-kit"
import { TaskList, TaskItem } from "@tiptap/extension-list"
import { TableKit } from "@tiptap/extension-table"
import Link from "@tiptap/extension-link"
import Placeholder from "@tiptap/extension-placeholder"
import { Markdown } from "@tiptap/markdown"
import { Lexer, Marked, Tokenizer } from "marked"

// --- Links -----------------------------------------------------------------

// A link is kept when it has no scheme at all (a relative path, `#anchor`,
// `?query`) or one of these. Notes are written by agents, so a `javascript:`,
// `data:` or `vbscript:` href is never made clickable.
const SAFE_SCHEMES = new Set(["http", "https", "mailto"])

export function isSafeHref(href) {
  if (typeof href !== "string") return false
  // Browsers drop tabs and newlines anywhere in a URL, and control characters before it.
  const scheme = /^[\0-\x20]*([a-z][a-z0-9+.-]*):/i.exec(href.replace(/[\t\n\r]/g, ""))
  return !scheme || SAFE_SCHEMES.has(scheme[1].toLowerCase())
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

// --- Raw HTML ----------------------------------------------------------------

// Raw HTML in a note is shown as the characters it is, never parsed: an agent's
// `<script>` or `<img onerror>` is text on the page, the same way the server-side
// renderer (MarkdownRenderer) escapes it. Without this, @tiptap/markdown hands
// HTML to the schema's parser, which drops whatever it has no node for — so the
// text would also vanish from the note the first time it was edited.
//
// marked's own HTML tokenizers decide what is HTML (every CommonMark form: tags,
// comments, processing instructions, declarations, CDATA, and when a block may
// interrupt a paragraph); their tokens are then handed on as text.
const markedDefaults = new Tokenizer()

const htmlAsText = {
  tokenizer: {
    html(src) {
      const token = markedDefaults.html.call(this, src)
      if (!token) return token
      const text = token.raw.replace(/\n+$/, "")
      return { type: "htmlText", raw: token.raw, text }
    },
    tag(src) {
      const token = markedDefaults.tag.call(this, src)
      if (!token) return token
      return { type: "text", raw: token.raw, text: token.raw, escaped: true }
    }
  }
}

// An HTML block has its own token type because marked's lexer appends to the token
// before it when that is a paragraph, and an HTML block has no queued text to append to.
const HtmlText = Extension.create({
  name: "htmlText",
  markdownTokenName: "htmlText",
  parseMarkdown: (token, helpers) => helpers.createNode("paragraph", {}, [ helpers.createTextNode(token.text) ])
})

// Whether marked reads all of `text` as one HTML block, and so back as these characters.
const isHtmlBlock = (text) => {
  if (!/^ {0,3}</.test(text)) return false
  const tokens = new Lexer({ gfm: true }).blockTokens(text)
  return tokens.length === 1 && tokens[0].type === "html"
}

// --- Whitespace ----------------------------------------------------------------

// The same block token holding `text`. Its tokenizer has just queued the old text
// for inline lexing, so the queue entry has to change with it.
function withText(lexer, token, text) {
  lexer.inlineQueue.at(-1).src = text
  return { ...token, text }
}

// marked reads whitespace the way an HTML renderer needs it. The editor's document
// is written back out as the note, so it needs the whitespace the note has:
//
// - Code text ends without the newline that belongs to the closing fence (or to the
//   end of an indented block). @tiptap/markdown writes that newline itself, so
//   keeping it would grow the block by a blank line on every save.
// - Continuation lines of a paragraph, or of an underlined heading, keep their
//   indentation. Otherwise an edit anywhere in the note would flatten text like
//   unfenced YAML.
const noteWhitespace = {
  tokenizer: {
    code(src) {
      const token = markedDefaults.code.call(this, src)
      return token && { ...token, text: token.text.replace(/\n+$/, "") }
    },
    fences(src) {
      const token = markedDefaults.fences.call(this, src)
      return token && { ...token, text: token.text.replace(/\n$/, "") }
    },
    paragraph(src) {
      const token = markedDefaults.paragraph.call(this, src)
      return token && withText(this.lexer, token, token.raw.replace(/\n$/, ""))
    },
    lheading(src) {
      const token = markedDefaults.lheading.call(this, src)
      return token && withText(this.lexer, token, token.raw.replace(/\n[^\n]*$/, "").trim())
    },
    br(src) {
      // Taking less of the source leaves the next line's indentation to its text.
      const token = markedDefaults.br.call(this, src)
      return token && { ...token, raw: token.raw.replace(/\n[ \t]+$/, "\n") }
    }
  }
}

// Tiptap's to-do list tokenizer runs before marked's own and swallows the blank
// lines above the list, which would drop extra ones from the note. Leave them to
// marked, which reports them as the space between two blocks.
const NotesTaskList = TaskList.extend({
  markdownTokenizer: {
    ...TaskList.config.markdownTokenizer,
    tokenize(src, ...rest) {
      if (/^[ \t]*\n/.test(src)) return undefined
      return TaskList.config.markdownTokenizer.tokenize(src, ...rest)
    }
  }
})

function notesMarked() {
  const marked = new Marked({ gfm: true })
  marked.use(htmlAsText)
  marked.use(noteWhitespace)
  return marked
}

// --- Serializing text ----------------------------------------------------------

// @tiptap/markdown backslash-escapes every `\ ` * _ [ ] ~` and entity-encodes every
// `& < >` in text. That keeps the markdown unambiguous, but it rewrites ordinary
// agent prose on the first edit — `snake_case` to `snake\_case`, `R&D` to
// `R&amp;D` — and agents then read it back that way. This escapes a character only
// where leaving it bare could change what the markdown means.
const ASCII_PUNCTUATION = /[!-/:-@[-`{-~]/
const ENTITY = /^&(?:#\d{1,7}|#x[0-9a-f]{1,6}|[a-z][a-z0-9]{1,31});/i
const AUTOLINK = /^<(?:[a-z][a-z0-9+.-]{1,31}:[^\s<>]*|[^\s<>@]+@[^\s<>]+)>/i
const ENTITY_START = /&(?=(?:#\d{1,7}|#x[0-9a-f]{1,6}|[a-z][a-z0-9]{1,31});)/gi
const HTML_TAG = Lexer.rules.inline.gfm.tag
const isSpace = (ch) => ch === undefined || /\s/.test(ch)
const isWordChar = (ch) => ch !== undefined && /[\p{L}\p{N}]/u.test(ch)

export function escapeText(text) {
  let out = ""
  for (let i = 0; i < text.length; i++) {
    const c = text[i]
    const prev = text[i - 1]
    const next = text[i + 1]
    const rest = text.slice(i)
    // An HTML tag is read back as the characters it is, so an escape inside it would
    // become part of the note.
    const tag = c === "<" && HTML_TAG.exec(rest)
    if (tag) {
      out += tag[0].replace(ENTITY_START, "&amp;")
      i += tag[0].length - 1
      continue
    }
    const lineStart = i === 0 || prev === "\n"

    if (lineStart) {
      // Things that would turn the line into a block: `1. `, `- `, `+ `, `# `,
      // `> `, or a line of `=`/`-` under another (a setext heading).
      const ordered = /^(\d{1,9})([.)])(?=\s|$)/.exec(rest)
      if (ordered) {
        out += `${ordered[1]}\\${ordered[2]}`
        i += ordered[0].length - 1
        continue
      }
      if (/^(?:[-+](?=\s|$)|#{1,6}(?=\s|$)|>|=+[ \t]*(?:\n|$)|-+[ \t]*(?:\n|$))/.test(rest)) {
        out += `\\${c}`
        continue
      }
    }

    switch (c) {
      case "\\":
        out += next !== undefined && ASCII_PUNCTUATION.test(next) ? "\\\\" : "\\"
        break
      case "`":
        out += "\\`"
        break
      case "*":
      case "_": {
        // A delimiter with whitespace on both sides cannot open or close
        // emphasis, nor can an underscore inside a word (`snake_case`).
        const inert = (!lineStart && isSpace(prev) && isSpace(next)) || (c === "_" && isWordChar(prev) && isWordChar(next))
        out += inert ? c : `\\${c}`
        break
      }
      case "[":
        // `[ ]` / `[x]` at the start of a list item would become a to-do, and
        // `[x]: url` a link definition.
        out += lineStart ? "\\[" : "["
        break
      case "]":
        // Escaping the `]` of `[text](url)` / `[text][ref]` is what stops it
        // being a link.
        out += next === "(" || next === "[" || next === ":" ? "\\]" : "]"
        break
      case "~":
        // Strikethrough needs a closing tilde; a lone `~5 min` is safe.
        out += prev === "~" || text.indexOf("~", i + 1) !== -1 ? "\\~" : "~"
        break
      case "&":
        out += ENTITY.test(rest) ? "&amp;" : "&"
        break
      case "<":
        // Raw HTML is read back as text (htmlAsText), so only an autolink needs
        // breaking.
        out += AUTOLINK.test(rest) ? "&lt;" : "<"
        break
      default:
        out += c
    }
  }
  return out
}

// The paragraphs of `doc` that marked reads as blocks, each with the width its lines
// are indented by in the markdown. A table cell and the first line of a to-do are
// read as inline text only, so they are left out. The width matters for a list item's
// first paragraph: Tiptap leaves its later lines unindented, which ends an HTML block.
function blockParagraphs(doc) {
  const found = new Map()
  const visit = (node, parent, index, itemIndent) => {
    if (node.type === "paragraph") {
      const inline = parent.type === "tableCell" || parent.type === "tableHeader" || (parent.type === "taskItem" && index === 0)
      if (!inline) found.set(node, index === 0 ? itemIndent : 0)
      return
    }
    (node.content || []).forEach((child, i) => {
      const marker = node.type === "orderedList" ? `${(node.attrs?.start ?? 1) + i}. ` : "- "
      visit(child, node, i, child.type === "listItem" ? marker.length : node.type === "listItem" ? itemIndent : 0)
    })
  }
  visit(doc, {}, 0, 0)
  return found
}

const NotesMarkdown = Markdown.extend({
  onBeforeCreate() {
    this.parent?.()
    const manager = this.editor.markdown
    const original = manager.encodeTextForMarkdown.bind(manager)
    const serialize = manager.serialize.bind(manager)
    let blocks = new Map()
    manager.serialize = (doc) => {
      blocks = blockParagraphs(doc)
      return serialize(doc)
    }
    manager.encodeTextForMarkdown = (text, node, parentNode) => {
      const inCode = (parentNode?.type != null && manager.codeTypes.has(parentNode.type)) ||
        (node.marks || []).some((m) => manager.codeTypes.has(typeof m === "string" ? m : m.type))
      if (inCode) return original(text, node, parentNode)
      const indent = blocks.get(parentNode)
      const alone = parentNode?.content?.length === 1 && !node.marks?.length
      if (indent === undefined || !alone || !isHtmlBlock(text)) return escapeText(text)
      return text.replace(/\n(?=[^\n])/g, `\n${" ".repeat(indent)}`)
    }
  }
})

// --- The editor ----------------------------------------------------------------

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
    NotesTaskList,
    TaskItem.configure({ nested: true }),
    TableKit.configure({ table: { resizable: false } }),
    Placeholder.configure({ placeholder }),
    HtmlText,
    NotesMarkdown.configure({ marked: notesMarked() })
  ]
}

// The editor's markdown, without the blank lines its trailing empty paragraph
// (always present so you can click below a list or code block) serializes to.
export function markdownOf(editor) {
  return editor.getMarkdown().replace(/\s+$/, "")
}

// Mount an editor on `element` showing `markdown`. `onChange(markdown)` fires for
// every transaction that changes the document. That includes ones nobody typed
// (ProseMirror appends a trailing paragraph on the first click), so the caller
// compares against what was loaded before treating it as an edit.
export function createNotesEditor(element, { markdown = "", placeholder = "", onChange, editorClass = "" } = {}) {
  return new Editor({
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
