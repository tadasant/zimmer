import { Controller } from "@hotwired/stimulus"

// Connects to data-controller="markdown-editor"
//
// Turns a markdown <textarea> into a WYSIWYG editor that you type into in place:
// the rendered document is the editing surface, and markdown shortcuts (`# `,
// `- `, `1. `, `[ ] `, `**bold**`, `> `, ```) become formatting as you type.
//
// The textarea stays the source of truth and keeps its markdown. Every edit
// writes the editor's markdown back into it and fires a bubbling `input` event,
// so whatever already listens to the textarea (session-notes autosave) works
// unchanged. To swap in new markdown from outside, set the textarea's value and
// dispatch `markdown-editor:load` on it — that reloads the editor without
// counting as an edit (deferred until the editor is on screen, so the hidden
// mobile/desktop twin does not re-parse the note on every keystroke).
//
// A document that serializes to what was loaded is not an edit. ProseMirror
// changes the document without anyone typing (a trailing paragraph appended on
// the first click), and the serializer re-spells a few things, so the textarea
// keeps the markdown exactly as loaded until the person really changes it — and
// gets it back verbatim if they undo to it.
//
// Until the editor bundle has loaded, `preview` shows the server-rendered,
// sanitized markdown. If the bundle cannot load at all, the plain textarea is
// shown instead, so the notes stay editable.
//
// The bundle (vendor/javascript/notes_editor.js, built from scripts/notes-editor)
// is imported on connect, not with the page, so pages without notes never pay
// for it.
export default class extends Controller {
  static targets = ["source", "surface", "preview"]
  static values = { placeholder: { type: String, default: "" } }

  async connect() {
    this.onLoad = () => this.reload()
    this.sourceTarget.addEventListener("markdown-editor:load", this.onLoad)

    let lib
    try {
      lib = await import("notes_editor")
    } catch (error) {
      console.error("[markdown-editor] editor failed to load; falling back to plain text", error)
      this.showFallback()
      return
    }
    if (!this.element.isConnected || this.editor) return

    this.lib = lib
    if (this.hasPreviewTarget) this.previewTarget.remove()
    // A page restored from Turbo's cache carries the previous visit's editor DOM
    // in its snapshot: inert, and stacked above the live one if left in place.
    this.surfaceTarget.replaceChildren()
    this.editor = lib.createNotesEditor(this.surfaceTarget, {
      markdown: this.sourceTarget.value,
      placeholder: this.placeholderValue,
      editorClass: "notes-editor focus:outline-none",
      onChange: (markdown) => this.write(markdown)
    })
    this.rememberLoaded()
    this.element.dataset.markdownEditorReady = "true"

    this.visibility = new IntersectionObserver((entries) => {
      if (entries.some((entry) => entry.isIntersecting) && this.stale) this.reload()
    })
    this.visibility.observe(this.surfaceTarget)
  }

  disconnect() {
    this.sourceTarget.removeEventListener("markdown-editor:load", this.onLoad)
    this.visibility?.disconnect()
    this.editor?.destroy()
    this.editor = null
    delete this.element.dataset.markdownEditorReady
  }

  // What the textarea held when the editor last loaded it, and what that
  // serializes to.
  rememberLoaded() {
    this.loaded = { source: this.sourceTarget.value, markdown: this.lib.markdownOf(this.editor) }
  }

  write(markdown) {
    const value = markdown === this.loaded.markdown ? this.loaded.source : markdown
    if (this.sourceTarget.value === value) return
    this.sourceTarget.value = value
    this.sourceTarget.dispatchEvent(new Event("input", { bubbles: true }))
  }

  reload() {
    if (!this.editor) return
    if (this.surfaceTarget.offsetParent === null) {
      this.stale = true
      return
    }
    this.stale = false
    if (this.sourceTarget.value === this.loaded.source) return
    this.lib.loadMarkdown(this.editor, this.sourceTarget.value)
    this.rememberLoaded()
  }

  showFallback() {
    if (this.hasPreviewTarget) this.previewTarget.remove()
    this.surfaceTarget.classList.add("hidden")
    this.sourceTarget.classList.remove("hidden")
  }
}
