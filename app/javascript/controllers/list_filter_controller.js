import { Controller } from "@hotwired/stimulus"

// A text box that narrows a list on the page to the items whose name contains
// every word typed. An item's name is its data-list-filter-name, so the other text
// in the item does not match.
export default class extends Controller {
  static targets = ["input", "item", "count"]

  apply() {
    const terms = this.inputTarget.value.toLowerCase().split(/\s+/).filter(Boolean)
    let shown = 0
    this.itemTargets.forEach(item => {
      const name = item.dataset.listFilterName.toLowerCase()
      const matches = terms.every(term => name.includes(term))
      item.classList.toggle("hidden", !matches)
      if (matches) shown += 1
    })
    this.countTarget.textContent = terms.length > 0 ? `${shown} of ${this.itemTargets.length} match` : ""
  }
}
