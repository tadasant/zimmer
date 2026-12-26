import { Controller } from "@hotwired/stimulus"

// The script trigger form's choice between TypeScript and a list of tool calls: shows
// the chosen one's fields. Both stay in the submission; the server reads the chosen one.
export default class extends Controller {
  static targets = ["choice", "fields"]

  connect() {
    this.show()
  }

  show() {
    const chosen = this.choiceTargets.find(choice => choice.checked)?.value
    this.fieldsTargets.forEach(fields => fields.classList.toggle("hidden", fields.dataset.kind !== chosen))
  }

  // Tab writes an indent in the code box. Escape first, then Tab, leaves it.
  indent(event) {
    if (event.key === "Escape") {
      this.leaving = true
      return
    }
    if (event.key !== "Tab" || event.shiftKey || this.leaving) {
      this.leaving = false
      return
    }

    event.preventDefault()
    const box = event.target
    box.setRangeText("  ", box.selectionStart, box.selectionEnd, "end")
  }
}
