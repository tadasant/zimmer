import { Controller } from "@hotwired/stimulus"
import { CoalescedRefresh } from "lib/coalesced_refresh"
import { replaceRegion } from "lib/live_region_backfill"

// Connects to data-controller="provenance-refresh", on the provenance <turbo-frame>.
//
// Keeps the Session hierarchy and Human messages panel current. The server announces
// which sessions changed, to every open session page at once, and this page refetches
// its own panel if the panel is about any of them. So the work is done once per page
// somebody is looking at, rather than once per session in the family.
//
// `data-provenance-session-ids` on the panel names every session its contents depend
// on. A change always names a session that was already in the graph (the parent of a
// new child, either end of an uncle edge), so a panel that does not list it cannot
// have been changed by it.
//
// A hidden tab waits until it is looked at: a refetch is a full panel render on a web
// server with few threads, and nobody is reading it.
export default class extends Controller {
  static values = {
    delay: { type: Number, default: 500 },
    interval: { type: Number, default: 5000 },
    fetchTimeout: { type: Number, default: 15000 }
  }

  connect() {
    // Sessions named while the panel's contents were in flight. Whether they concern
    // this page can only be judged against the panel that arrives: a child spawned
    // since the last render is not on the old one.
    this.unjudged = new Set()

    this.refresher = new CoalescedRefresh(() => this.refetch(), {
      delay: this.delayValue,
      interval: this.intervalValue,
      ready: () => document.visibilityState !== "hidden"
    })

    this.boundChanged = this.changed.bind(this)
    this.boundVisibilityChange = () => this.refresher.schedule()
    this.boundFrameLoad = this.judge.bind(this)
    document.addEventListener("provenance:changed", this.boundChanged)
    document.addEventListener("visibilitychange", this.boundVisibilityChange)
    this.element.addEventListener("turbo:frame-load", this.boundFrameLoad)
  }

  disconnect() {
    document.removeEventListener("provenance:changed", this.boundChanged)
    document.removeEventListener("visibilitychange", this.boundVisibilityChange)
    this.element.removeEventListener("turbo:frame-load", this.boundFrameLoad)
    this.refresher.stop()
  }

  changed(event) {
    for (const id of event.detail.sessionIds) this.unjudged.add(id)
    if (this.panel && !this.refresher.running) this.judge()
  }

  judge() {
    const panel = this.panel
    if (!panel) return

    const shown = new Set((panel.dataset.provenanceSessionIds || "").split(" "))
    const concerned = Array.from(this.unjudged).some((id) => shown.has(id))
    this.unjudged.clear()
    if (concerned) this.refresher.request()
  }

  // Throwing means "try again": a network blip, or a server mid-deploy. A redirect or a
  // 4xx is an answer (signed out, session gone), and asking again would not change it.
  async refetch() {
    // Asked for before this refresh began, so this response already covers them.
    this.unjudged.clear()

    const response = await fetch(this.element.src, {
      headers: { Accept: "text/html" },
      credentials: "same-origin",
      cache: "no-store",
      signal: AbortSignal.timeout(this.fetchTimeoutValue)
    })
    if (response.status >= 500) throw new Error(`provenance panel answered ${response.status}`)
    if (response.redirected || !response.ok) return

    const fresh = new DOMParser().parseFromString(await response.text(), "text/html")
    const panel = this.panel
    const source = panel && fresh.getElementById(panel.id)
    if (!source) return

    replaceRegion(panel, source)
    this.judge()
  }

  get panel() {
    return this.element.querySelector("[data-provenance-session-ids]")
  }
}
