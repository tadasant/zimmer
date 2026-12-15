import { Controller } from "@hotwired/stimulus"

// Connects to data-controller="disclosure-memory"
//
// Keeps a reader's open/closed choice on the <details data-disclosure="…">
// inside this element when a Turbo Stream replaces the markup they sit in.
//
// The Session hierarchy and Human messages disclosures are server-rendered
// closed, and detaching an uncle edge answers with a stream that replaces the
// partial holding them (UncleLinksController). Without this, that answer would
// snap shut the disclosure the reader had just clicked in. The panel's own
// refreshes do not arrive as streams; provenance_refresh_controller keeps the
// disclosures open through those.
export default class extends Controller {
  connect() {
    this.boundBeforeStreamRender = this.beforeStreamRender.bind(this)
    document.addEventListener("turbo:before-stream-render", this.boundBeforeStreamRender)
  }

  disconnect() {
    document.removeEventListener("turbo:before-stream-render", this.boundBeforeStreamRender)
  }

  beforeStreamRender(event) {
    const open = this.openKeys()
    if (open.size === 0) return

    const render = event.detail.render
    event.detail.render = async (streamElement) => {
      await render(streamElement)
      this.restore(open)
    }
  }

  openKeys() {
    const keys = new Set()
    for (const details of this.element.querySelectorAll("details[data-disclosure]")) {
      if (details.open) keys.add(details.dataset.disclosure)
    }
    return keys
  }

  restore(keys) {
    for (const details of this.element.querySelectorAll("details[data-disclosure]")) {
      if (keys.has(details.dataset.disclosure)) details.open = true
    }
  }
}
