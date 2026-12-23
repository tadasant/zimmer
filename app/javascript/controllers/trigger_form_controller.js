import { Controller } from "@hotwired/stimulus"

// Handles trigger form interactivity including:
// - Adding/removing trigger conditions
// - Condition type switching (Slack, MCP Event, Schedule, Zimmer Event, GitHub) per condition card
// - Schedule mode switching (Recurring/One-time) per condition card
// - Schedule unit-dependent field visibility (day of week, time, timezone)
export default class extends Controller {
  static targets = [
    "conditionsContainer", "conditionCard", "conditionTypeSelect",
    "slackConfig", "scheduleConfig", "aoEventConfig", "systemEventConfig",
    "githubConfig", "githubLabelFields", "githubIssueFields",
    "mcpEventConfig", "mcpEventServer", "mcpEventServerList", "mcpEventNameList", "mcpEventStatus",
    "channelSelect", "channelStatus", "channelId", "channelName",
    "channelManual", "channelManualInput", "slackChannelField", "slackEventTypeSelect",
    "unitSelect", "dayOfWeekContainer", "timeContainer", "timezoneContainer",
    "scheduleModeRadio", "recurringFields", "oneTimeFields", "scheduledAtInput",
    "destroyField", "conditionNumber",
    "promptHelp",
    "reuseSubOptions"
  ]
  static values = {
    slackConfigured: Boolean,
    channelsUrl: { type: String, default: "/triggers/channels" },
    mcpEventSourcesUrl: { type: String, default: "/triggers/mcp_event_sources" },
    conditions: Array,
    conditionIndex: { type: Number, default: 0 }
  }

  connect() {
    // Track the highest condition index for generating new condition fields
    this.conditionIndexValue = this.conditionCardTargets.length

    // Initialize schedule field visibility for each existing condition
    this.conditionCardTargets.forEach(card => {
      const unitSelect = card.querySelector("[data-trigger-form-target='unitSelect']")
      if (unitSelect) {
        this.updateScheduleFieldsInCard(card, unitSelect.value)
      }

      // Initialize schedule mode visibility (recurring vs one-time)
      const checkedRadio = card.querySelector("[data-trigger-form-target='scheduleModeRadio']:checked")
      if (checkedRadio) {
        this.updateScheduleModeInCard(card, checkedRadio.value)
      }

      // Initialize GitHub field visibility (and the disabled state that keeps a
      // non-GitHub condition from submitting empty repos/labels into its config)
      const typeSelect = card.querySelector("[data-trigger-form-target='conditionTypeSelect']")
      this.updateGithubFieldsInCard(card, typeSelect ? typeSelect.value : "")

      // Same for the two event_name selects, which share one name — the server
      // renders the right disabled state, and this keeps the DOM self-correcting
      // rather than leaving the two sibling mechanisms working differently.
      this.updateEventNameFieldsInCard(card, typeSelect ? typeSelect.value : "")

      // Initialize the Slack channel field's visibility for the saved event type
      const eventTypeSelect = card.querySelector("[data-trigger-form-target='slackEventTypeSelect']")
      if (eventTypeSelect) this.applySlackEventType(card, eventTypeSelect.value)

      // Lazily load the channel dropdown for any card whose Slack config is already visible
      this.maybeLoadChannels(card)

      this.updateMcpEventFieldsInCard(card, typeSelect ? typeSelect.value : "")
    })
  }

  // Re-broadcast an agent-root change as the document-level event the catalog
  // multi-selects listen for, so they can reset to that root's defaults.
  //
  // They cannot take a plain `change->` action off the select: each renders its
  // own `data-controller="catalog-multiselect"` element (Stimulus registers an
  // identifier once per element, and there are four of them), which puts the
  // select outside every one of them. The new-session form gets the same event
  // from agent-root-select#selectRoot.
  announceAgentRoot(event) {
    document.dispatchEvent(
      new CustomEvent("ao:agent-root-changed", { detail: { agentRootName: event.target.value } })
    )
  }

  // Show/hide reuse sub-options when the reuse_session checkbox is toggled
  toggleReuseSubOptions(event) {
    if (this.hasReuseSubOptionsTarget) {
      this.reuseSubOptionsTarget.classList.toggle("hidden", !event.target.checked)
    }
  }

  // Handle condition type change within a condition card
  handleConditionTypeChange(event) {
    const card = event.target.closest("[data-trigger-form-target='conditionCard']")
    if (!card) return

    const type = event.target.value

    const slackConfig = card.querySelector("[data-trigger-form-target='slackConfig']")
    const scheduleConfig = card.querySelector("[data-trigger-form-target='scheduleConfig']")
    const aoEventConfig = card.querySelector("[data-trigger-form-target='aoEventConfig']")
    const systemEventConfig = card.querySelector("[data-trigger-form-target='systemEventConfig']")

    if (slackConfig) slackConfig.classList.toggle("hidden", type !== "slack")
    if (scheduleConfig) scheduleConfig.classList.toggle("hidden", type !== "schedule")
    if (aoEventConfig) aoEventConfig.classList.toggle("hidden", type !== "ao_event")
    if (systemEventConfig) systemEventConfig.classList.toggle("hidden", type !== "system_event")

    this.updateEventNameFieldsInCard(card, type)
    this.updateGithubFieldsInCard(card, type)
    this.updateMcpEventFieldsInCard(card, type)

    // Lazily load the channel list the first time this card's Slack config is shown
    if (type === "slack") this.loadChannelsForCard(card)
  }

  // Handle the Slack event-type select changing within a condition card
  handleSlackEventTypeChange(event) {
    const card = event.target.closest("[data-trigger-form-target='conditionCard']")
    if (!card) return

    this.applySlackEventType(card, event.target.value)
  }

  // dm_message watches DM conversations and never a channel, so hide the picker
  // for it -- and blank the hidden inputs behind the picker, not just the widget.
  //
  // Hiding alone would leave a channel_id on the submitted configuration that the
  // poller never reads: a record that looks configured for a channel it ignores,
  // and a stale value that silently reappears if the type is switched back. The
  // other channel-optional types (bot_mention, the passive listeners) genuinely
  // use channel_id when it is set, so this is deliberately scoped to dm_message.
  applySlackEventType(card, eventType) {
    const field = card.querySelector("[data-trigger-form-target='slackChannelField']")
    if (!field) return

    const dmOnly = eventType === "dm_message"
    field.classList.toggle("hidden", dmOnly)
    if (!dmOnly) return

    const channelId = card.querySelector("[data-trigger-form-target='channelId']")
    const channelName = card.querySelector("[data-trigger-form-target='channelName']")
    if (channelId) channelId.value = ""
    if (channelName) channelName.value = ""
  }

  // Disable whichever event_name select is hidden.
  //
  // ao_event and system_event are different vocabularies on the same
  // configuration key, so a card carries two selects both named
  // `configuration[event_name]`. Leaving the hidden one enabled submits the key
  // twice and the LAST one in the DOM wins, which silently overwrote an
  // ao_event condition's chosen event with the empty system_event select.
  // Disabling keeps a card submitting exactly the one event it is showing.
  updateEventNameFieldsInCard(card, type) {
    const aoSelect = card.querySelector("[data-trigger-form-target='aoEventConfig'] select")
    const systemSelect = card.querySelector("[data-trigger-form-target='systemEventConfig'] select")

    if (aoSelect) aoSelect.disabled = type !== "ao_event"
    if (systemSelect) systemSelect.disabled = type !== "system_event"
  }

  // Show/hide the GitHub fields for a card, and disable the ones that are hidden.
  //
  // Disabling is what keeps the submitted configuration honest. Both GitHub types share
  // one repos textarea, so without it a Slack condition would post an empty `repos` array
  // into its own config, a github_issue condition would post a `labels` array the UI never
  // showed it — a stale label filter the model would then have to guess about — and a
  // github_label condition would post an `exclude_labels` array that nothing consults.
  updateGithubFieldsInCard(card, type) {
    const githubConfig = card.querySelector("[data-trigger-form-target='githubConfig']")
    const labelFields = card.querySelector("[data-trigger-form-target='githubLabelFields']")
    const isGithub = type === "github_label" || type === "github_issue"

    if (githubConfig) {
      githubConfig.classList.toggle("hidden", !isGithub)
      const repos = githubConfig.querySelector("textarea[name*='[repos]']")
      if (repos) repos.disabled = !isGithub
    }

    if (labelFields) {
      const showLabels = type === "github_label"
      labelFields.classList.toggle("hidden", !showLabels)
      labelFields.querySelectorAll("input, select, textarea").forEach(el => { el.disabled = !showLabels })
    }

    const issueFields = card.querySelector("[data-trigger-form-target='githubIssueFields']")
    if (issueFields) {
      const showIssueFields = type === "github_issue"
      issueFields.classList.toggle("hidden", !showIssueFields)
      issueFields.querySelectorAll("input, select, textarea").forEach(el => { el.disabled = !showIssueFields })
    }
  }

  // Show/hide a card's MCP event fields, disabled while hidden like the GitHub ones. Showing them
  // loads the swept roster of event-publishing servers into the server field's suggestions.
  updateMcpEventFieldsInCard(card, type) {
    const config = card.querySelector("[data-trigger-form-target='mcpEventConfig']")
    if (!config) return

    const isMcpEvent = type === "mcp_event"
    config.classList.toggle("hidden", !isMcpEvent)
    config.querySelectorAll("input, select, textarea").forEach(el => { el.disabled = !isMcpEvent })
    if (isMcpEvent) this.loadMcpEventSourcesForCard(card)
  }

  loadMcpEventSourcesForCard(card) {
    const list = card.querySelector("[data-trigger-form-target='mcpEventServerList']")
    if (!list || card.dataset.mcpEventSourcesLoaded === "true") return
    card.dataset.mcpEventSourcesLoaded = "true"

    if (!this.mcpEventSourcesPromise) {
      this.mcpEventSourcesPromise = this.fetchMcpEventSources(this.mcpEventSourcesUrlValue)
    }
    this.mcpEventSourcesPromise
      .then((data) => {
        (data.sources || []).forEach((source) => {
          const option = document.createElement("option")
          option.value = source.server
          option.textContent = source.title || source.server
          list.appendChild(option)
        })
        const server = card.querySelector("[data-trigger-form-target='mcpEventServer']")
        if (server && server.value) this.describeMcpEventServer(card, server.value)
      })
      .catch(() => {})
  }

  handleMcpEventServerChange(event) {
    const card = event.target.closest("[data-trigger-form-target='conditionCard']")
    if (card) this.describeMcpEventServer(card, event.target.value.trim())
  }

  // Ask the named server for its event types now, and offer them as the event field's suggestions,
  // with what each takes as arguments.
  describeMcpEventServer(card, server) {
    const list = card.querySelector("[data-trigger-form-target='mcpEventNameList']")
    const status = card.querySelector("[data-trigger-form-target='mcpEventStatus']")
    if (!server || !list) return

    const setStatus = (text, isError = false) => {
      if (!status) return
      status.textContent = text
      status.classList.toggle("text-red-600", isError)
      status.classList.toggle("text-gray-500", !isError)
    }

    setStatus(`Asking ${server} for its events…`)
    const url = `${this.mcpEventSourcesUrlValue}?server=${encodeURIComponent(server)}`
    this.fetchMcpEventSources(url)
      .then((data) => {
        list.replaceChildren()
        const events = (data.sources && data.sources[0] && data.sources[0].events) || []
        if (!data.publishes_events) {
          setStatus(`${server} does not declare the MCP Events extension.`, true)
          return
        }
        events.forEach((descriptor) => {
          const option = document.createElement("option")
          option.value = descriptor.name
          // The spec's optional display name, then the description; a datalist shows the name as the value.
          option.textContent = [ descriptor.title, descriptor.description ].filter(Boolean).join(" — ") || descriptor.name
          list.appendChild(option)
        })
        const described = events.map((descriptor) => {
          const args = Object.keys((descriptor.inputSchema && descriptor.inputSchema.properties) || {})
          const label = descriptor.title ? `${descriptor.title} (${descriptor.name})` : descriptor.name
          return `${label}${args.length ? ` — arguments: ${args.join(", ")}` : ""}`
        })
        setStatus(events.length ? `Publishes: ${described.join("; ")}` : `${server} publishes no events right now.`)
      })
      .catch((error) => setStatus(`Could not ask ${server} for its events (${error.message}).`, true))
  }

  fetchMcpEventSources(url) {
    return fetch(url, { headers: { Accept: "application/json" } })
      .then(async (response) => {
        const data = await response.json().catch(() => ({}))
        if (!response.ok) throw new Error(data.error || `HTTP ${response.status}`)
        return data
      })
  }

  // ── Slack channel dropdown ──────────────────────────────────────────────
  // The channel list is fetched lazily (only when a Slack condition is shown)
  // and shared across every condition card via a single cached promise.

  // Load channels for a card only if its Slack config is currently visible.
  maybeLoadChannels(card) {
    const slackConfig = card.querySelector("[data-trigger-form-target='slackConfig']")
    if (slackConfig && !slackConfig.classList.contains("hidden")) {
      this.loadChannelsForCard(card)
    }
  }

  // Populate a card's channel dropdown, fetching the list on first use.
  loadChannelsForCard(card) {
    const select = card.querySelector("[data-trigger-form-target='channelSelect']")
    if (!select || card.dataset.channelsLoaded === "true") return
    card.dataset.channelsLoaded = "true"

    if (!this.slackConfiguredValue) {
      this.setChannelStatus(card, "Slack is not configured (SLACK_BOT_TOKEN is missing). Enter a channel ID manually.", true)
      this.revealManual(card)
      return
    }

    this.setChannelStatus(card, "Loading channels…")
    this.fetchChannels()
      .then((channels) => {
        this.populateChannelSelect(card, channels)
        if (channels.length === 0) {
          this.setChannelStatus(card, "No channels found. The bot may not have been added to any channels yet — you can enter a channel ID manually.", true)
          this.revealManual(card)
        } else {
          this.setChannelStatus(card, `${channels.length} channel${channels.length === 1 ? "" : "s"} available.`)
        }
      })
      .catch((error) => {
        this.setChannelStatus(card, `Couldn't load channels: ${error.message}. Enter a channel ID manually.`, true)
        this.revealManual(card)
      })
  }

  // Fetch (and cache) the channel list. Shared across all cards.
  fetchChannels() {
    if (!this.channelsPromise) {
      this.channelsPromise = fetch(this.channelsUrlValue, { headers: { Accept: "application/json" } })
        .then(async (response) => {
          const data = await response.json().catch(() => ({}))
          if (!response.ok) throw new Error(data.error || `HTTP ${response.status}`)
          return data.channels || []
        })
    }
    return this.channelsPromise
  }

  // Render the fetched channels as <option>s, preserving the current selection.
  populateChannelSelect(card, channels) {
    const select = card.querySelector("[data-trigger-form-target='channelSelect']")
    const channelIdField = card.querySelector("[data-trigger-form-target='channelId']")
    const channelNameField = card.querySelector("[data-trigger-form-target='channelName']")
    if (!select) return

    const currentId = channelIdField ? channelIdField.value : ""
    const sorted = channels.slice().sort((a, b) => a.name.localeCompare(b.name))

    let html = '<option value="">— Select a channel —</option>'
    let found = false
    sorted.forEach((ch) => {
      const selected = ch.id === currentId ? " selected" : ""
      if (ch.id === currentId) found = true
      const prefix = ch.is_private ? "🔒 " : "#"
      html += `<option value="${this.escapeAttr(ch.id)}" data-channel-name="${this.escapeAttr(ch.name)}"${selected}>${prefix}${this.escapeHtml(ch.name)}</option>`
    })

    // Keep a saved channel that is no longer in the accessible list so the
    // existing trigger is not silently reset to blank.
    if (currentId && !found) {
      const savedName = channelNameField ? channelNameField.value : ""
      const label = savedName ? `#${this.escapeHtml(savedName)}` : this.escapeHtml(currentId)
      html += `<option value="${this.escapeAttr(currentId)}" data-channel-name="${this.escapeAttr(savedName)}" selected>${label} (not in accessible list)</option>`
    }

    select.innerHTML = html
  }

  // Sync the hidden channel_id / channel_name fields from the dropdown selection.
  handleChannelSelect(event) {
    const card = event.target.closest("[data-trigger-form-target='conditionCard']")
    if (!card) return

    const option = event.target.selectedOptions[0]
    const channelIdField = card.querySelector("[data-trigger-form-target='channelId']")
    const channelNameField = card.querySelector("[data-trigger-form-target='channelName']")
    const manualInput = card.querySelector("[data-trigger-form-target='channelManualInput']")

    const id = option ? option.value : ""
    const label = option ? (option.dataset.channelName || "") : ""
    if (channelIdField) channelIdField.value = id
    if (channelNameField) channelNameField.value = label
    if (manualInput) manualInput.value = id
  }

  // Toggle the manual channel-ID fallback input.
  toggleChannelManual(event) {
    const card = event.target.closest("[data-trigger-form-target='conditionCard']")
    if (!card) return
    const manual = card.querySelector("[data-trigger-form-target='channelManual']")
    if (!manual) return

    const nowHidden = manual.classList.toggle("hidden")
    if (!nowHidden) {
      const input = manual.querySelector("[data-trigger-form-target='channelManualInput']")
      if (input) input.focus()
    }
  }

  // Sync the hidden channel_id field from the manual input. Clear the name cache
  // so it can't disagree with a hand-entered ID — the poller resolves the name
  // from the ID when channel_name is blank.
  handleChannelManualInput(event) {
    const card = event.target.closest("[data-trigger-form-target='conditionCard']")
    if (!card) return
    const channelIdField = card.querySelector("[data-trigger-form-target='channelId']")
    const channelNameField = card.querySelector("[data-trigger-form-target='channelName']")
    if (channelIdField) channelIdField.value = event.target.value.trim()
    if (channelNameField) channelNameField.value = ""
  }

  revealManual(card) {
    const manual = card.querySelector("[data-trigger-form-target='channelManual']")
    if (manual) manual.classList.remove("hidden")
  }

  setChannelStatus(card, message, isError = false) {
    const status = card.querySelector("[data-trigger-form-target='channelStatus']")
    if (!status) return
    status.textContent = message
    status.classList.toggle("text-red-500", isError)
    status.classList.toggle("text-gray-500", !isError)
  }

  escapeHtml(value) {
    return String(value == null ? "" : value)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
  }

  escapeAttr(value) {
    return this.escapeHtml(value).replace(/"/g, "&quot;")
  }

  // Handle schedule mode change (recurring vs one-time) within a condition card
  handleScheduleModeChange(event) {
    const card = event.target.closest("[data-trigger-form-target='conditionCard']")
    if (!card) return

    this.updateScheduleModeInCard(card, event.target.value)
  }

  // Update schedule mode visibility (recurring vs one-time fields) within a specific card.
  // Disables inputs in hidden sections so duplicate-name fields (e.g., timezone) don't
  // submit conflicting values.
  updateScheduleModeInCard(card, mode) {
    const recurringFields = card.querySelector("[data-trigger-form-target='recurringFields']")
    const oneTimeFields = card.querySelector("[data-trigger-form-target='oneTimeFields']")

    if (recurringFields) {
      const hidden = mode !== "recurring"
      recurringFields.classList.toggle("hidden", hidden)
      recurringFields.querySelectorAll("input, select").forEach(el => el.disabled = hidden)
    }
    if (oneTimeFields) {
      const hidden = mode !== "one_time"
      oneTimeFields.classList.toggle("hidden", hidden)
      oneTimeFields.querySelectorAll("input, select").forEach(el => el.disabled = hidden)
    }
  }

  // Handle schedule unit change within a condition card
  handleUnitChange(event) {
    const card = event.target.closest("[data-trigger-form-target='conditionCard']")
    if (!card) return

    this.updateScheduleFieldsInCard(card, event.target.value)
  }

  // Update schedule field visibility based on selected unit within a specific card
  updateScheduleFieldsInCard(card, unit) {
    const dayOfWeekContainer = card.querySelector("[data-trigger-form-target='dayOfWeekContainer']")
    const timeContainer = card.querySelector("[data-trigger-form-target='timeContainer']")
    const timezoneContainer = card.querySelector("[data-trigger-form-target='timezoneContainer']")

    if (dayOfWeekContainer) {
      dayOfWeekContainer.classList.toggle("hidden", unit !== "weeks")
    }

    if (timeContainer) {
      const showTime = ["days", "weeks"].includes(unit)
      timeContainer.classList.toggle("hidden", !showTime)
    }

    if (timezoneContainer) {
      const showTimezone = ["days", "weeks"].includes(unit)
      timezoneContainer.classList.toggle("hidden", !showTimezone)
    }
  }

  // Add a new condition card
  addCondition() {
    const index = this.conditionIndexValue
    this.conditionIndexValue = index + 1

    const template = this.buildConditionTemplate(index)
    this.conditionsContainerTarget.insertAdjacentHTML("beforeend", template)

    this.renumberConditions()
  }

  // Remove a condition card (marks for destruction if persisted, removes from DOM if new)
  removeCondition(event) {
    const card = event.target.closest("[data-trigger-form-target='conditionCard']")
    if (!card) return

    // If there's a destroy field and an [id] hidden input, this is a persisted record - mark for destruction
    const destroyField = card.querySelector("[data-trigger-form-target='destroyField']")
    const idField = card.querySelector("input[name*='[id]'][type='hidden']")
    if (destroyField && idField) {
      destroyField.value = "1"
      card.classList.add("hidden")
    } else {
      card.remove()
    }

    this.renumberConditions()
  }

  // Renumber visible condition cards
  renumberConditions() {
    let num = 1
    this.conditionCardTargets.forEach(card => {
      if (!card.classList.contains("hidden")) {
        const numberEl = card.querySelector("[data-trigger-form-target='conditionNumber']")
        if (numberEl) numberEl.textContent = num
        num++
      }
    })
  }

  // Build HTML template for a new condition card
  buildConditionTemplate(index) {
    const name = `trigger[trigger_conditions_attributes][${index}]`
    return `
      <div class="border border-gray-200 rounded-lg p-4 bg-gray-50" data-trigger-form-target="conditionCard">
        <div class="flex justify-between items-start mb-3">
          <h4 class="text-sm font-medium text-gray-900">Condition #<span data-trigger-form-target="conditionNumber">${index + 1}</span></h4>
          <div class="flex items-center">
            <input type="hidden" name="${name}[_destroy]" value="0" data-trigger-form-target="destroyField">
            <button type="button"
                    data-action="click->trigger-form#removeCondition"
                    class="text-gray-400 hover:text-red-500 text-sm"
                    title="Remove condition">
              <svg class="h-5 w-5" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                <path stroke-linecap="round" stroke-linejoin="round" stroke-width="2" d="M6 18L18 6M6 6l12 12"/>
              </svg>
            </button>
          </div>
        </div>

        <div class="mb-3">
          <label class="block text-sm font-medium text-gray-700 mb-2">Type <span class="text-red-500">*</span></label>
          <select name="${name}[condition_type]"
                  class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 pr-8"
                  data-action="change->trigger-form#handleConditionTypeChange"
                  data-trigger-form-target="conditionTypeSelect">
            <option value="">Select condition type...</option>
            <option value="slack">Slack - Channel messages or @mentions</option>
            <option value="mcp_event">MCP Event - An event an MCP server publishes</option>
            <option value="schedule">Schedule - Time-based (recurring or one-time)</option>
            <option value="ao_event">Zimmer Event - Internal system event</option>
            <option value="system_event">System Event - The deployment changed state</option>
            <option value="github_label">GitHub Label - A label is added to a PR or issue</option>
            <option value="github_issue">GitHub Issue - A new issue is opened</option>
          </select>
        </div>

        <div data-trigger-form-target="slackConfig" class="hidden space-y-3">
          <div data-trigger-form-target="slackChannelField">
            <label class="block text-sm font-medium text-gray-700 mb-1">Slack Channel <span class="text-red-500">*</span></label>
            <input type="hidden" name="${name}[configuration][channel_id]" data-trigger-form-target="channelId">
            <input type="hidden" name="${name}[configuration][channel_name]" data-trigger-form-target="channelName">
            <select data-trigger-form-target="channelSelect"
                    data-action="change->trigger-form#handleChannelSelect"
                    class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 pr-8">
              <option value="">— Select a channel —</option>
            </select>
            <p data-trigger-form-target="channelStatus" class="mt-1 text-xs text-gray-500"></p>
            <div data-trigger-form-target="channelManual" class="hidden mt-2">
              <input type="text" data-trigger-form-target="channelManualInput" data-action="input->trigger-form#handleChannelManualInput" placeholder="Channel ID (e.g., C0A6BF8T45R)" class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2">
              <p class="mt-1 text-xs text-gray-500">Enter the channel ID directly. Find it in the channel's details in Slack, or in the channel URL.</p>
            </div>
            <button type="button" data-action="click->trigger-form#toggleChannelManual" class="mt-1 text-xs text-indigo-600 hover:text-indigo-500">Enter channel ID manually</button>
            <p class="mt-1 text-xs text-gray-500">For "Bot mention" and the passive-listening types, leave the channel blank to monitor all channels the bot is in (plus DMs, for "Bot mention"). "Direct message" ignores the channel entirely — it watches DMs only.</p>
          </div>
          <div>
            <label class="block text-sm font-medium text-gray-700 mb-1">Event Type</label>
            <select name="${name}[configuration][event_type]"
                    data-trigger-form-target="slackEventTypeSelect"
                    data-action="change->trigger-form#handleSlackEventTypeChange"
                    class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 pr-8">
              <option value="new_message">New message - All messages in channel</option>
              <option value="bot_mention">Bot mention - @mentions and DMs from allowed users</option>
              <option value="dm_message">Direct message - Any DM to Zimmer (allow-list applies)</option>
              <option value="passive_listen_thread">Passive listen: threads - Replies in threads Zimmer has joined, no @mention needed</option>
              <option value="passive_listen_channel">Passive listen: channels - Messages in channels Zimmer posted in recently</option>
            </select>
            <p class="mt-1 text-xs text-gray-500">Choose how this Slack condition fires. "Bot mention" and the passive-listening types only process messages from authorized users, and never fire on Zimmer's own or another app's messages. The two passive types are separate so a trigger can carry either or both — its conditions are ORed. "Threads" has no time limit; "channels" applies while Zimmer has posted at the top level of that channel within the last 6 hours.</p>
          </div>
          <div>
            <label class="block text-sm font-medium text-gray-700 mb-1">Acknowledge with a reaction <span class="text-gray-400 font-normal">(optional)</span></label>
            <input type="text" name="${name}[configuration][ack_reaction]" placeholder="eyes" autocomplete="off" autocapitalize="none"
                   class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2">
            <p class="mt-1 text-xs text-gray-500">Zimmer adds this emoji to each message the moment the trigger fires on it, before the session starts. Leave blank for none. It stays on the message, even when the session decides not to reply, so on passive listening pick one that does not promise an answer. Needs the bot's <code>reactions:write</code> scope.</p>
          </div>
        </div>

        <div data-trigger-form-target="mcpEventConfig" class="hidden space-y-3">
          <p class="text-xs text-gray-500">Fires one session per event (or per burst, with a coalesce key) a catalog MCP server publishes through the MCP Events extension, polled about once a minute with the credentials a session would get for that server. Payload fields are untrusted: write them <code class="bg-gray-100 px-1 rounded break-all">{{event.text|untrusted}}</code>, or <code class="bg-gray-100 px-1 rounded break-all">{{event.channel_id|id}}</code> for an identifier. <code class="bg-gray-100 px-1 rounded">{{event_id}}</code> is safe to write bare.</p>
          <div>
            <label class="block text-sm font-medium text-gray-700 mb-1">Server <span class="text-red-500">*</span></label>
            <input type="text" name="${name}[configuration][server]" list="mcp_event_${index}_servers" placeholder="slack-zimmer" autocomplete="off" disabled
                   data-trigger-form-target="mcpEventServer" data-action="change->trigger-form#handleMcpEventServerChange"
                   class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 font-mono">
            <datalist id="mcp_event_${index}_servers" data-trigger-form-target="mcpEventServerList"></datalist>
            <p class="mt-1 text-xs text-gray-500 break-words" data-trigger-form-target="mcpEventStatus">The catalog name of a remote MCP server that publishes events.</p>
          </div>
          <div>
            <label class="block text-sm font-medium text-gray-700 mb-1">Event <span class="text-red-500">*</span></label>
            <input type="text" name="${name}[configuration][event_name]" list="mcp_event_${index}_events" placeholder="slack-zimmer__message_posted" autocomplete="off" disabled
                   class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 font-mono">
            <datalist id="mcp_event_${index}_events" data-trigger-form-target="mcpEventNameList"></datalist>
          </div>
          <div>
            <label class="block text-sm font-medium text-gray-700 mb-1">Arguments <span class="text-gray-400 font-normal">(optional, JSON)</span></label>
            <textarea name="${name}[configuration][arguments]" rows="3" placeholder='{"addressed_to_bot": true}' disabled
                      class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 font-mono"></textarea>
            <p class="mt-1 text-xs text-gray-500">Sent to the server with every poll; the event type's input schema says what it takes. Changing the server, event or arguments starts the condition over from now.</p>
          </div>
          <div>
            <label class="block text-sm font-medium text-gray-700 mb-1">Payload filters <span class="text-gray-400 font-normal">(optional, JSON)</span></label>
            <textarea name="${name}[configuration][payload_filters]" rows="2" placeholder='{"user_id": ["U0123ABCD"]}' disabled
                      class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 font-mono"></textarea>
            <p class="mt-1 text-xs text-gray-500">Payload field =&gt; the values allowed to fire, checked by Zimmer on every event. Use it for who may trigger a session, even when the server filters too.</p>
          </div>
          <div>
            <label class="block text-sm font-medium text-gray-700 mb-1">Coalesce key <span class="text-gray-400 font-normal">(optional, payload field)</span></label>
            <input type="text" name="${name}[configuration][coalesce_key]" placeholder="chat_id" autocomplete="off" disabled
                   class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 font-mono">
            <p class="mt-1 text-xs text-gray-500">Events with the same value for this payload field, within the trigger&#39;s coalesce window, start one session; the rest are folded into it. <code>chat_id</code> makes one burst in one WhatsApp chat one session. Leave blank for one session per event.</p>
          </div>
          <div>
            <label class="block text-sm font-medium text-gray-700 mb-1">Serves <span class="text-gray-400 font-normal">(optional)</span></label>
            <select name="${name}[configuration][serves]" disabled
                    class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2">
              <option value="">Fire a session per event</option>
              <option value="slack_passive">Slack passive listening on this trigger</option>
            </select>
            <p class="mt-1 text-xs text-gray-500">Slack passive listening hands each Slack message to this trigger&#39;s passive-listening conditions, which fire only on a reply in a thread Zimmer is in or a message in a channel it posted in recently. The poller still catches anything this misses.</p>
          </div>
          <div>
            <label class="block text-sm font-medium text-gray-700 mb-1">Acknowledge with a reaction <span class="text-gray-400 font-normal">(optional)</span></label>
            <input type="text" name="${name}[configuration][ack_reaction]" placeholder="eyes" autocomplete="off" autocapitalize="none" disabled
                   class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2">
            <p class="mt-1 text-xs text-gray-500">For Slack message events only, from a server named in <code>MCP_EVENT_SLACK_SERVERS</code>: Zimmer adds this emoji to each message the moment the trigger fires on it, before the session starts. Leave blank for none. It stays on the message, even when the session decides not to reply. With &ldquo;Serves&rdquo; set, choose it on the passive-listening Slack condition instead.</p>
          </div>
        </div>

        <div data-trigger-form-target="scheduleConfig" class="hidden space-y-3">
          <div>
            <label class="block text-sm font-medium text-gray-700 mb-1">Schedule Mode <span class="text-red-500">*</span></label>
            <div class="flex gap-4">
              <label class="inline-flex items-center">
                <input type="radio" name="${name}[_schedule_mode]" value="recurring" checked
                       data-trigger-form-target="scheduleModeRadio"
                       data-action="change->trigger-form#handleScheduleModeChange"
                       class="focus:ring-indigo-500 h-4 w-4 text-indigo-600 border-gray-300">
                <span class="ml-2 text-sm text-gray-700">Recurring</span>
              </label>
              <label class="inline-flex items-center">
                <input type="radio" name="${name}[_schedule_mode]" value="one_time"
                       data-trigger-form-target="scheduleModeRadio"
                       data-action="change->trigger-form#handleScheduleModeChange"
                       class="focus:ring-indigo-500 h-4 w-4 text-indigo-600 border-gray-300">
                <span class="ml-2 text-sm text-gray-700">One-time</span>
              </label>
            </div>
          </div>

          <div data-trigger-form-target="recurringFields" class="space-y-3">
            <div>
              <label class="block text-sm font-medium text-gray-700 mb-1">Frequency <span class="text-red-500">*</span></label>
              <div class="flex items-center gap-2">
                <span class="text-sm text-gray-700 font-medium">Every</span>
                <input type="number" name="${name}[configuration][interval]" value="1" min="1" class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 w-20 sm:text-sm border-gray-300 rounded-md px-3 py-2">
                <select name="${name}[configuration][unit]" data-trigger-form-target="unitSelect" data-action="change->trigger-form#handleUnitChange" class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 sm:text-sm border-gray-300 rounded-md px-3 py-2 pr-8">
                  <option value="">select...</option>
                  <option value="minutes">minutes</option>
                  <option value="hours">hours</option>
                  <option value="days">days</option>
                  <option value="weeks">weeks</option>
                </select>
              </div>
            </div>

            <div data-trigger-form-target="dayOfWeekContainer" class="hidden">
              <label class="block text-sm font-medium text-gray-700 mb-1">Day of Week <span class="text-red-500">*</span></label>
              <select name="${name}[configuration][day_of_week]" class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 pr-8">
                <option value="">Select day...</option>
                <option value="monday">Monday</option>
                <option value="tuesday">Tuesday</option>
                <option value="wednesday">Wednesday</option>
                <option value="thursday">Thursday</option>
                <option value="friday">Friday</option>
                <option value="saturday">Saturday</option>
                <option value="sunday">Sunday</option>
              </select>
            </div>

            <div data-trigger-form-target="timeContainer" class="hidden">
              <label class="block text-sm font-medium text-gray-700 mb-1">Time <span class="text-red-500">*</span></label>
              <input type="time" name="${name}[configuration][time]" class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2">
            </div>

            <div data-trigger-form-target="timezoneContainer" class="hidden">
              <label class="block text-sm font-medium text-gray-700 mb-1">Timezone</label>
              <select name="${name}[configuration][timezone]" class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 pr-8">
                <option value="UTC">UTC</option>
                <option value="Eastern Time (US & Canada)">(GMT-05:00) Eastern Time (US & Canada)</option>
                <option value="Central Time (US & Canada)">(GMT-06:00) Central Time (US & Canada)</option>
                <option value="Mountain Time (US & Canada)">(GMT-07:00) Mountain Time (US & Canada)</option>
                <option value="Pacific Time (US & Canada)">(GMT-08:00) Pacific Time (US & Canada)</option>
              </select>
            </div>

            <div>
              <label class="block text-sm font-medium text-gray-700 mb-1">Only when reachable</label>
              <input type="text" name="${name}[configuration][require_reachable]" placeholder="e.g. imessage-tadas-mbp" class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2">
              <p class="mt-1 text-xs text-gray-500">Catalog MCP servers, comma-separated. While any is unreachable the schedule stays due and starts nothing; it fires once they have all answered for the dwell below.</p>
            </div>

            <div>
              <label class="block text-sm font-medium text-gray-700 mb-1">Reachable for (minutes)</label>
              <input type="number" name="${name}[configuration][reachable_dwell_minutes]" min="0" max="240" placeholder="10" class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 w-24 sm:text-sm border-gray-300 rounded-md px-3 py-2">
            </div>

            <div>
              <label class="block text-sm font-medium text-gray-700 mb-1">Reachable only if it lists</label>
              <div class="flex flex-wrap gap-2">
                <select name="${name}[configuration][reachable_tools_include_mode]" aria-label="How many of the listed tools must be present" class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 sm:text-sm border-gray-300 rounded-md px-3 py-2 pr-8">
                  <option value="any" selected>any of</option>
                  <option value="all">all of</option>
                </select>
                <input type="text" name="${name}[configuration][reachable_tools_include]" placeholder="e.g. send_message" class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block min-w-0 flex-1 sm:text-sm border-gray-300 rounded-md px-3 py-2">
              </div>
              <p class="mt-1 text-xs text-gray-500">Tool names or patterns (<code>*</code>, <code>?</code>), comma-separated. Leave blank to accept any tool not excluded below.</p>
            </div>

            <div>
              <label class="block text-sm font-medium text-gray-700 mb-1">Unreachable if it lists</label>
              <input type="text" name="${name}[configuration][reachable_tools_exclude]" value="troubleshoot_host" placeholder="nothing excluded" class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2">
              <p class="mt-1 text-xs text-gray-500">Defaults to <code>troubleshoot_host</code>, the one tool strad lists for a host that is offline. Names match with or without strad's <code>&lt;slug&gt;__</code> prefix. Cleared, with nothing to include either, any answer to <code>tools/list</code> counts as reachable.</p>
            </div>
          </div>

          <div data-trigger-form-target="oneTimeFields" class="hidden space-y-3">
            <div>
              <label class="block text-sm font-medium text-gray-700 mb-1">Scheduled Date & Time <span class="text-red-500">*</span></label>
              <input type="datetime-local" name="${name}[configuration][scheduled_at]"
                     data-trigger-form-target="scheduledAtInput"
                     class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2">
              <p class="mt-1 text-xs text-gray-500">The trigger fires once at this time, then auto-disables.</p>
            </div>

            <div>
              <label class="block text-sm font-medium text-gray-700 mb-1">Timezone</label>
              <select name="${name}[configuration][timezone]"
                      class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 pr-8">
                <option value="UTC">UTC</option>
                <option value="Eastern Time (US & Canada)">(GMT-05:00) Eastern Time (US & Canada)</option>
                <option value="Central Time (US & Canada)">(GMT-06:00) Central Time (US & Canada)</option>
                <option value="Mountain Time (US & Canada)">(GMT-07:00) Mountain Time (US & Canada)</option>
                <option value="Pacific Time (US & Canada)">(GMT-08:00) Pacific Time (US & Canada)</option>
              </select>
            </div>
          </div>
        </div>

        <div data-trigger-form-target="aoEventConfig" class="hidden space-y-3">
          <div>
            <label class="block text-sm font-medium text-gray-700 mb-1">Event <span class="text-red-500">*</span></label>
            <select name="${name}[configuration][event_name]" disabled class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 pr-8">
              <option value="">Select event...</option>
              <option value="session_needs_input">Session transitions to needs_input</option>
              <option value="session_failed">Session transitions to failed</option>
              <option value="session_archived">Session archived</option>
              <option value="account_needs_reauth">Account needs re-authentication</option>
            </select>
            <p class="mt-1 text-xs text-gray-500">Session events fire when an autonomous session transitions to the selected state; sessions created by this trigger are excluded to prevent loops. "Account needs re-authentication" is about a runtime account, not a session — it fires when one can no longer refresh its token, at most once every 12 hours per account.</p>
          </div>
        </div>

        <div data-trigger-form-target="systemEventConfig" class="hidden space-y-3">
          <div>
            <label class="block text-sm font-medium text-gray-700 mb-1">Event <span class="text-red-500">*</span></label>
            <select name="${name}[configuration][event_name]" disabled class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 pr-8">
              <option value="">Select event...</option>
              <option value="quota_available">Quota available again (the account pool recovered)</option>
              <option value="no_sessions_in_progress">Fleet has room for more work (few enough sessions running — rate-limited; tune on /inference)</option>
            </select>
            <p class="mt-1 text-xs text-gray-500">Deployment-wide events, each fired once on the edge rather than on every check. "Quota available again" fires when the Claude Code account pool goes from serving nothing to serving something, and is what wakes quota-parked spot sessions. "Fleet has room for more work" fires when the deployment has been RUNNING fewer sessions than its configured ceiling for the whole of its configured stretch, with nothing parked on a quota outage and a pool that can serve. Sessions sitting in waiting do not count — most of them are asleep on their own wake rather than queueing for a slot. It cannot fire again until the fleet reaches that ceiling, and no more often than the cooldown allows, so it is a wake for a fleet with capacity to spare rather than one per check. All three numbers are set on the Backlog top-up card on /inference.</p>
          </div>
        </div>

        <div data-trigger-form-target="githubConfig" class="hidden space-y-3">
          <div>
            <label class="block text-sm font-medium text-gray-700 mb-1">Repositories <span class="text-red-500">*</span></label>
            <textarea name="${name}[configuration][repos][]" rows="3" disabled placeholder="owner/repo&#10;owner/another-repo" class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 font-mono"></textarea>
            <p class="mt-1 text-xs text-gray-500">One <code class="bg-gray-100 px-1 rounded">owner/name</code> per line. All repos are checked in a single GitHub search request, so adding repos costs no extra API budget.</p>
          </div>

          <div data-trigger-form-target="githubLabelFields" class="hidden space-y-3">
            <div>
              <label class="block text-sm font-medium text-gray-700 mb-1">Watch <span class="text-red-500">*</span></label>
              <select name="${name}[configuration][target]" disabled class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 pr-8">
                <option value="pull_request">Pull requests</option>
                <option value="issue">Issues</option>
              </select>
            </div>

            <div>
              <label class="block text-sm font-medium text-gray-700 mb-1">Labels <span class="text-red-500">*</span></label>
              <textarea name="${name}[configuration][labels][]" rows="2" disabled placeholder="ready to merge" class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 font-mono"></textarea>
              <p class="mt-1 text-xs text-gray-500">One label per line. The condition fires when <strong>any</strong> of them is added.</p>
            </div>
          </div>

          <div data-trigger-form-target="githubIssueFields" class="hidden space-y-3">
            <div>
              <label class="block text-sm font-medium text-gray-700 mb-1">Exclude labels <span class="text-gray-400 font-normal">(optional)</span></label>
              <textarea name="${name}[configuration][exclude_labels][]" rows="2" disabled placeholder="hold issue work gate" class="shadow-sm focus:ring-indigo-500 focus:border-indigo-500 block w-full sm:text-sm border-gray-300 rounded-md px-3 py-2 font-mono"></textarea>
              <p class="mt-1 text-xs text-gray-500">One label per line. An issue carrying <strong>any</strong> of them does not fire this condition. The label must be on the issue when it is <em>created</em>; a label added afterwards can lose the race with the next poll.</p>
            </div>
          </div>

          <div class="rounded-md bg-blue-50 border border-blue-200 p-3">
            <p class="text-xs text-blue-800">
              Fires on the <strong>event</strong>, not the current state. An item that already carries the label (or already exists) when you save this condition is recorded as a baseline on the first poll and does <strong>not</strong> fire retroactively. Removing and re-adding a label fires again. Editing the repos or labels above re-baselines the condition.
            </p>
          </div>
        </div>
      </div>
    `
  }
}
