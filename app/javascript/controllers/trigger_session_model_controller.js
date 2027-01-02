import { Controller } from "@hotwired/stimulus"

// The trigger form's model and effort pickers.
//
// A trigger names an agent root but no runtime, so the root decides which models are
// offered, and the model (the root's own when none is picked) decides which effort
// levels are. The root arrives as the document-level "ao:agent-root-changed" event
// that trigger-form broadcasts. A choice the new root or model does not take goes back
// to "Default", whose value is blank. The effort field hides for a model that takes
// none but still submits blank, which clears a level stored earlier.
export default class extends Controller {
  static targets = ["model", "effort", "effortField"]
  static values = {
    // { roots: { name: { runtime, model } }, models: { runtime: [id] },
    //   efforts: { runtime: { model: { levels: [], default } } } }
    choices: Object,
    root: String
  }

  connect() {
    this.boundRootChanged = this.handleRootChanged.bind(this)
    document.addEventListener("ao:agent-root-changed", this.boundRootChanged)
  }

  disconnect() {
    document.removeEventListener("ao:agent-root-changed", this.boundRootChanged)
  }

  handleRootChanged(event) {
    this.rootValue = event.detail?.agentRootName || ""

    const root = this.currentRoot()
    const models = root ? (this.choicesValue.models[root.runtime] || []) : []
    // Before reading the value: a filtered list cannot take every assignment.
    this.modelTarget.dispatchEvent(new CustomEvent("option-filter:reset"))
    this.fill(this.modelTarget, root ? `Default (${root.model})` : "Default for the agent root", models)
    this.renderEffort()
  }

  renderEffort() {
    const root = this.currentRoot()
    const model = this.modelTarget.value || root?.model
    const choice = root && (this.choicesValue.efforts[root.runtime] || {})[model]

    this.effortFieldTarget.classList.toggle("hidden", !choice)
    this.fill(this.effortTarget, choice ? `Default (${choice.default})` : "Default", choice ? choice.levels : [])
  }

  currentRoot() {
    return this.choicesValue.roots[this.rootValue]
  }

  // Rebuild a select's options, keeping the selected one when it is still offered.
  fill(select, defaultLabel, values) {
    const previous = select.value
    select.replaceChildren(new Option(defaultLabel, ""), ...values.map(value => new Option(value, value)))
    select.value = values.includes(previous) ? previous : ""
  }
}
