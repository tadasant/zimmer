// The browser half of BroadcastService#provenance_changed.
//
// `<turbo-stream action="provenance_changed" session-ids="12 9">` carries no markup. It
// says which sessions gained or lost an edge, or a human message, and leaves it to each
// open panel to decide whether that concerns it (provenance_refresh_controller).
import { Turbo } from "@hotwired/turbo-rails"

Turbo.StreamActions.provenance_changed = function () {
  const sessionIds = (this.getAttribute("session-ids") || "").split(" ").filter(Boolean)
  document.dispatchEvent(new CustomEvent("provenance:changed", { detail: { sessionIds } }))
}
