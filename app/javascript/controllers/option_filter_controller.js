import { Controller } from "@hotwired/stimulus"

// A text box that narrows a long <select>, for model pickers that can list
// hundreds of models. It stays hidden while the list is short.
//
// Options are taken out of the <select> rather than hidden, because iOS Safari
// shows hidden ones. The selected option and a blank "Default" one always stay, so
// typing never changes what the form submits.
//
// Other controllers own the same <select>. One that rebuilds its options needs to
// do nothing: the observer adopts the new list. One that assigns `select.value`
// fires "option-filter:reset" at the <select> first, because a value whose option
// is filtered out cannot be assigned.
export default class extends Controller {
  static targets = ["select", "box", "input", "count"]
  static values = { threshold: { type: Number, default: 25 } }

  connect() {
    this.observer = new MutationObserver(() => this.adopt())
    this.boundReset = this.reset.bind(this)
    this.selectTarget.addEventListener("option-filter:reset", this.boundReset)
    // Turbo's snapshot of the page must hold the whole list, or coming back to it
    // would adopt the narrowed one.
    document.addEventListener("turbo:before-cache", this.boundReset)
    this.adopt()
  }

  disconnect() {
    this.reset()
    this.observer.disconnect()
    this.selectTarget.removeEventListener("option-filter:reset", this.boundReset)
    document.removeEventListener("turbo:before-cache", this.boundReset)
  }

  // Takes the options the <select> holds as the whole list.
  adopt() {
    this.options = Array.from(this.selectTarget.options)
    this.inputTarget.value = ""
    this.countTarget.textContent = ""
    this.boxTarget.classList.toggle("hidden", this.options.length <= this.thresholdValue)
    this.observe()
  }

  reset() {
    // Options another controller wrote a moment ago, which the observer has not
    // reported yet, are the new list rather than something to undo.
    if (this.observer.takeRecords().length > 0) return this.adopt()
    if (this.inputTarget.value === "") return

    this.inputTarget.value = ""
    this.apply()
  }

  apply() {
    const terms = this.inputTarget.value.toLowerCase().split(/\s+/).filter(Boolean)
    const choices = this.options.filter(option => option.value !== "")
    const matches = new Set(choices.filter(option => {
      const text = `${option.value} ${option.textContent}`.toLowerCase()
      return terms.every(term => text.includes(term))
    }))

    const selected = this.selectTarget.value
    this.observer.disconnect()
    this.selectTarget.replaceChildren(...this.options.filter(option =>
      matches.has(option) || option.value === "" || option.value === selected))
    this.selectTarget.value = selected
    this.observe()

    this.countTarget.textContent = terms.length > 0 ? `${matches.size} of ${choices.length} models match` : ""
  }

  // Enter in the box would submit the form around it.
  ignoreEnter(event) {
    event.preventDefault()
  }

  observe() {
    this.observer.observe(this.selectTarget, { childList: true })
  }
}
