import { Controller } from "@hotwired/stimulus"

// The "Open in app" bar (shared/_open_in_app_bar). Rendered hidden and shown
// here unless it was dismissed on this browser, so a dismissed bar never
// flashes on the next page. Dismissal is per browser and does not expire:
// someone without the app says so once.
const DISMISSED_KEY = "zimmer:open-in-app-dismissed"

export default class extends Controller {
  connect() {
    if (!this.dismissed()) this.element.classList.replace("hidden", "flex")
  }

  dismiss() {
    try {
      localStorage.setItem(DISMISSED_KEY, "1")
    } catch (_) {
      // Private browsing with storage off: hide it for this page only.
    }
    this.element.classList.replace("flex", "hidden")
  }

  dismissed() {
    try {
      return localStorage.getItem(DISMISSED_KEY) === "1"
    } catch (_) {
      return false
    }
  }
}
