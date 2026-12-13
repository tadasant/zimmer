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
// counting as an edit.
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
    this.editor = lib.createNotesEditor(this.surfaceTarget, {
      markdown: this.sourceTarget.value,
      placeholder: this.placeholderValue,
      editorClass: "notes-editor prose-notes focus:outline-none",
      onChange: (markdown) => this.write(markdown)
    })
    this.element.dataset.markdownEditorReady = "true"
  }

  disconnect() {
    this.sourceTarget.removeEventListener("markdown-editor:load", this.onLoad)
    this.editor?.destroy()
    this.editor = null
  }

  write(markdown) {
    if (this.sourceTarget.value === markdown) return
    this.sourceTarget.value = markdown
    this.sourceTarget.dispatchEvent(new Event("input", { bubbles: true }))
  }

  reload() {
    if (!this.editor) return
    if (this.lib.markdownOf(this.editor) === this.sourceTarget.value) return
    this.lib.loadMarkdown(this.editor, this.sourceTarget.value)
  }

  focus() {
    this.editor?.commands.focus("end")
  }

  showFallback() {
    if (this.hasPreviewTarget) this.previewTarget.remove()
    this.surfaceTarget.classList.add("hidden")
    this.sourceTarget.classList.remove("hidden")
  }
}
