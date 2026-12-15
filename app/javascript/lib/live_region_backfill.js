// Bring a page back up to date without navigating.
//
// Turbo Stream broadcasts are fire-and-forget. A page whose ActionCable socket
// died missed every update sent while it was away, and re-subscribing cannot
// replay them — only the server can say what the page should look like now.
// Re-rendering the whole document does recover that content, at the cost of
// everything the reader had accumulated on screen: scroll position, open
// disclosures, expanded items, the drawer. On iOS the socket dies on every
// reopen of a standalone PWA, so that cost is paid every single time the user
// switches back to the app.
//
// This recovers the same content by fetching the page the server would render
// now and reconciling only the regions broadcasts actually target. Everything
// else — the document the reader was looking at — is left untouched.
//
// Regions declare how they reconcile with `data-live-region`, and the values
// mirror what the broadcasts do to them (see BroadcastService):
//
//   append   Broadcasts only add children — the timeline. Children the live page
//            lacks are appended in server order and nothing already on screen is
//            touched, so older pages pulled in by infinite scroll and any
//            expanded item survive. A child marked `data-live-transient` (the
//            empty-state placeholder) is dropped once the server stops rendering
//            it, because a broadcast would have removed it too.
//   replace  Broadcasts swap the whole element — status badge, header actions,
//            metadata, the composer. Swapped when the server's copy differs.
//   sync     Broadcasts add, replace AND remove children — the dashboard's
//            session grids, the elicitation banners. Reconciled by id, in the
//            server's order.
//   members  As `sync`, but a child on both sides is kept exactly as it is: each
//            holds live regions of its own that reconcile themselves. Your
//            board's categories.
//
// A region inside an element marked `data-live-hold` is left alone: something is
// being dragged there, and the controller that set the mark catches up after.
//
// Two things are never taken away from the reader: a region they are working in
// (see `inUse`), and a `sync` region showing a different page from the one the
// server just rendered (see `paginatedElsewhere`).

// A region holding an edit in progress is left alone, whatever the server says.
// Losing an update is recoverable — the next broadcast carries it, and the user
// can pull to refresh. Losing half-typed text is not.
import { isPendingRemoval } from "lib/optimistic_actions"

function inUse(element) {
  if (element.contains(document.activeElement)) return true
  if (element.matches("input, textarea") && isDirty(element)) return true

  return Array.from(element.querySelectorAll("input, textarea")).some(isDirty)
}

function isDirty(field) {
  if (field.type === "checkbox" || field.type === "radio") {
    return field.checked !== field.defaultChecked
  }
  return !isEmptyValue(field.value) && field.value !== field.defaultValue
}

// Text being entered, or a value the server did not render. Narrower than `inUse`:
// a button someone clicked last keeps the focus, and is no reason to keep a whole
// category on the board after it has left.
function beingEdited(element) {
  const active = document.activeElement
  if (element.contains(active) && active.matches("input, textarea, select")) return true

  return Array.from(element.querySelectorAll("input, textarea")).some(isDirty)
}

// Hidden fields that carry a JSON collection start life empty and are reset to
// an empty collection rather than to "" — image-attachment writes `[]` back
// after the last attachment is removed. Treating that as an edit in progress
// would pin the composer as in-use for the rest of the page's life.
function isEmptyValue(value) {
  const trimmed = String(value ?? "").trim()
  return trimmed === "" || trimmed === "[]" || trimmed === "{}"
}

// A `sync` region reconciles by removing children the server did not render, and
// that is only sound when both copies are showing the same page. The dashboard's
// category sections page inside their own <turbo-frame> without changing
// window.location, so a re-fetch of that URL returns page 1 — and syncing it
// would silently throw away the page the reader had paged to.
function paginatedElsewhere(live, source) {
  return (live.dataset.livePage || null) !== (source.dataset.livePage || null)
}

function childrenWithIds(element) {
  return Array.from(element.children).filter((child) => child.id)
}

function liveChildById(parent, id) {
  return Array.from(parent.children).find((child) => child.id === id)
}

// Take the node if it already exists somewhere in the document — a card that
// moved between grids — rather than importing a second copy under the same id.
// Whether `id` names a session element this page has taken away ahead of the
// server's answer (see lib/optimistic_actions.js).
function pendingRemoval(id) {
  const match = /^(?:session|board_v2_row|ranked_row)_(\d+)$/.exec(id || "")
  return match ? isPendingRemoval("session", match[1]) : false
}

// The same goes for the members of any region inside it: a category that has
// just come into view brings rows the page may still be showing elsewhere.
function adopt(sourceChild) {
  document.getElementById(sourceChild.id)?.remove()
  const node = document.importNode(sourceChild, true)
  for (const member of node.querySelectorAll("[data-live-region] > [id]")) {
    if (pendingRemoval(member.id)) member.remove()
    else document.getElementById(member.id)?.remove()
  }
  return node
}

function appendMissing(live, source) {
  let changed = 0

  // Source rows ahead of the first one already on screen are older history,
  // not updates the page missed: the server's copy can reach further back than
  // the page has loaded (the transcript renders only its newest rows and pages
  // the rest in), and appending those would put old rows below the newest one.
  // With no row in common, everything in the source is newer than the page, and
  // all of it is appended.
  const sourceChildren = childrenWithIds(source)
  const firstShared = sourceChildren.findIndex((child) => document.getElementById(child.id))

  for (const child of sourceChildren.slice(Math.max(firstShared, 0))) {
    // Anywhere in the document, not just this region: an item that moved is
    // still on screen, and importing a second copy would duplicate it.
    if (document.getElementById(child.id)) continue
    live.appendChild(document.importNode(child, true))
    changed += 1
  }

  // A placeholder the server has stopped rendering ("No activity yet") would
  // otherwise sit above the items that just arrived.
  for (const child of Array.from(live.querySelectorAll("[data-live-transient]"))) {
    if (!child.id) continue
    if (Array.from(source.querySelectorAll("[data-live-transient]")).some((s) => s.id === child.id)) continue
    child.remove()
    changed += 1
  }

  return changed
}

// A disclosure the reader opened is their state, not the server's: the server
// renders every `<details data-disclosure>` closed. Carried onto the server's
// copy before comparing, so an open disclosure neither reads as a difference
// nor comes back shut.
function carryDisclosureState(live, source) {
  const open = new Set(
    Array.from(live.querySelectorAll("details[data-disclosure][open]")).map((details) => details.dataset.disclosure)
  )
  for (const details of source.querySelectorAll("details[data-disclosure]")) {
    details.open = open.has(details.dataset.disclosure)
  }
}

function replaceElement(live, source) {
  if (inUse(live)) return null

  return replaceRegion(live, source)
}

// Swap in the server's copy of one region, keeping the reader's open disclosures.
// Returns the new element, or null when nothing differed. It does not ask whether the
// region is in use, so it is only for one with no fields to lose: clicking a
// disclosure open leaves the focus on its summary, and that must not pin it.
export function replaceRegion(live, source) {
  carryDisclosureState(live, source)
  if (live.isEqualNode(source)) return null

  const replacement = document.importNode(source, true)
  live.replaceWith(replacement)
  return replacement
}

function syncChildren(live, source, { redraw }) {
  if (paginatedElsewhere(live, source)) return 0

  let changed = 0
  const sourceChildren = childrenWithIds(source)
  const sourceIds = new Set(sourceChildren.map((child) => child.id))

  for (const child of Array.from(live.children)) {
    if (!child.id || sourceIds.has(child.id) || (redraw ? inUse(child) : beingEdited(child))) continue
    child.remove()
    changed += 1
  }

  // Walk the server's order and pull each child into place behind the last one,
  // so a card broadcast as a prepend lands at the top rather than the bottom.
  let previous = null

  for (const sourceChild of sourceChildren) {
    const existing = liveChildById(live, sourceChild.id)
    let node = existing

    if (!existing) {
      // A card or row this page took to the trash at the click, whose archive the
      // server has not yet answered: the server's copy still lists it, and must not
      // put it back.
      if (pendingRemoval(sourceChild.id)) continue
      node = adopt(sourceChild)
      changed += 1
    } else if (redraw) {
      const replacement = replaceElement(existing, sourceChild)
      if (replacement) {
        node = replacement
        changed += 1
      }
    }

    const slot = previous ? previous.nextSibling : live.firstChild
    if (node !== slot) live.insertBefore(node, slot)
    previous = node
  }

  return changed
}

// Reconcile every marked region in `document` against the same region in a
// freshly fetched copy of the page. Returns the number of regions changed.
//
// `within` narrows that to the regions inside one element. The drawer passes its
// detail body: the fresh copy is a drawer body, and a dashboard region that
// happens to share an id with something in it is not the drawer's to rewrite.
//
// `redraw: false` keeps the children a `sync` region already has instead of
// swapping in the server's copies, for a page whose socket never dropped: it
// missed no redraw, only a change in what belongs where.
export function backfillLiveRegions(freshDocument, { within = document, redraw = true } = {}) {
  let changed = 0

  for (const live of within.querySelectorAll("[data-live-region][id]")) {
    // A region nested inside one that was just replaced is already current, and
    // its node is no longer in the document.
    if (!live.isConnected) continue

    if (live.closest("[data-live-hold]")) continue

    const source = freshDocument.getElementById(live.id)
    if (!source) continue

    switch (live.dataset.liveRegion) {
      case "append":
        changed += appendMissing(live, source) > 0 ? 1 : 0
        break
      case "sync":
        changed += syncChildren(live, source, { redraw }) > 0 ? 1 : 0
        break
      case "members":
        changed += syncChildren(live, source, { redraw: false }) > 0 ? 1 : 0
        break
      default:
        changed += replaceElement(live, source) ? 1 : 0
    }
  }

  return changed
}
