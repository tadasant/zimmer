import Foundation

/// The fake's live conversations: one Live Mode thread already under way with voice on (a spoken
/// question, a delegation through the Zimmer gateway, a spoken answer), so the screens have
/// something to show, and typed turns that are answered at once.
struct FakeLiveState: Sendable {
    var conversations: [Int: LiveConversation]
    var turns: [Int: [LiveTurn]]
    var nextConversationID = 30
    var nextTurnID = 500
    /// The Live settings set away from their default, by key.
    var settingOverrides: [String: JSONValue] = [:]
    var guidance = ""
    var settingsHistory: [LiveSettingChange] = []
    var nextSettingChangeID = 1
    /// Every call-telemetry batch the app sent.
    var telemetryBatches: [LiveTelemetryBatch] = []
    /// Every standby connection granted (`livePrewarmGrant`).
    var prewarmMints = 0
    /// Zimmer's Live setting *Paid standby cap per day* above 0. Off, as the server's default is.
    var paidStandby = false
    /// Every voice-engine ledger row the app reported (`reportLiveUsage`).
    var usageEvents: [LiveUsageEvent] = []
    /// Every delegation the app asked Zimmer to answer.
    var delegations: [String] = []

    /// A few of the server's fields, enough for the settings screen to show each kind.
    static let settingFields: [LiveSettingField] = [
        LiveSettingField(key: "text_model", path: "text", type: .choice, label: "Text model",
                         help: "Answers typed turns, through Chat Completions with tools.",
                         options: [.init(value: "gpt-6-luna", label: "gpt-6-luna — fastest (today's default)"),
                                   .init(value: "gpt-6-sol", label: "gpt-6-sol — stronger, slower")],
                         defaultValue: .string("gpt-6-luna")),
        LiveSettingField(key: "voice_name", path: "voice", type: .choice, label: "Voice",
                         help: "Takes effect on the next call: OpenAI fixes a call's voice once it has spoken.",
                         options: ["marin", "cedar", "alloy", "verse"].map { LiveSettingField.Option(value: $0, label: $0) },
                         defaultValue: .string("marin"), midCall: false),
        LiveSettingField(key: "voice_speed", path: "voice", type: .float, label: "Speaking speed",
                         help: "A multiple of normal speed, 0.25 to 1.5. Changes mid-call, from the next reply.",
                         min: 0.25, max: 1.5, defaultValue: .number(1.0), midCall: true),
        LiveSettingField(key: "voice_turn_detection", path: "voice", type: .choice, label: "Turn detection",
                         help: "How the model decides you have finished talking.",
                         options: [.init(value: "semantic_vad", label: "Semantic — waits until you sound finished"),
                                   .init(value: "server_vad", label: "Silence — answers after a fixed pause")],
                         defaultValue: .string("semantic_vad"), midCall: true),
        LiveSettingField(key: "voice_vad_eagerness", path: "voice", type: .choice, label: "Eagerness (semantic)",
                         help: "How soon semantic turn detection answers.",
                         options: [.init(value: "auto", label: "auto (medium)"), .init(value: "low", label: "low — waits longest (up to 8s)"),
                                   .init(value: "medium", label: "medium (up to 4s)"), .init(value: "high", label: "high — answers soonest (up to 2s)")],
                         defaultValue: .string("auto"), midCall: true),
        LiveSettingField(key: "voice_vad_threshold", path: "voice", type: .float, label: "Threshold (silence)",
                         help: "How loud counts as speech, for silence turn detection. Higher ignores more background noise.",
                         min: 0.1, max: 0.95, defaultValue: .number(0.5), midCall: true),
        LiveSettingField(key: "voice_vad_prefix_padding_ms", path: "voice", type: .integer, label: "Prefix padding ms (silence)",
                         help: "Audio kept from before speech was detected.",
                         min: 0, max: 1_000, defaultValue: .number(300), midCall: true),
        LiveSettingField(key: "voice_vad_silence_duration_ms", path: "voice", type: .integer, label: "Silence duration ms (silence)",
                         help: "How long a pause ends your turn.",
                         min: 200, max: 3_000, defaultValue: .number(500), midCall: true),
        LiveSettingField(key: "voice_max_output_tokens", path: "voice", type: .integer, label: "Voice max output tokens",
                         help: "A cap on one spoken reply. Blank is no cap.",
                         min: 128, max: 4_096, midCall: true),
        LiveSettingField(key: "voice_listening", path: "voice", type: .choice, label: "Listening",
                         help: "Which lines get an answer.",
                         options: [.init(value: "always", label: "Always — answers everything it hears (a private space, the car)"),
                                   .init(value: "wake_word", label: "Wake word — answers only lines that say “Zimmer”"),
                                   .init(value: "dynamic", label: "Dynamic — answers only lines it judges were said to it")],
                         defaultValue: .string("always"), midCall: true),
        LiveSettingField(key: "voice_noise_reduction", path: "voice", type: .choice, label: "Noise reduction",
                         help: "Filters the microphone before the model hears it. Blank is off.",
                         options: [.init(value: "near_field", label: "near field — headphones, a phone at your ear"),
                                   .init(value: "far_field", label: "far field — laptop or car microphone")],
                         midCall: true),
        LiveSettingField(key: "voice_engine", path: "engine", type: .choice, label: "Voice engine",
                         help: "What runs a voice call. Takes effect on the next call. An engine that cannot run falls back to OpenAI Realtime, and the call says why.",
                         options: [.init(value: "openai_realtime", label: "OpenAI Realtime — today's engine (default)"),
                                   .init(value: "gpt_live_claude", label: "GPT-Live front end, Claude reasoning — experimental"),
                                   .init(value: "livekit_claude", label: "LiveKit cascade with Claude — not built yet, falls back")],
                         defaultValue: .string("openai_realtime")),
        LiveSettingField(key: "voice_claude_model", path: "engine", type: .choice, label: "Claude model",
                         help: "The model the experimental engines reason and run tools with. Takes effect on the next delegation.",
                         options: [.init(value: "claude-sonnet-5-5", label: "claude-sonnet-5-5 (default)"),
                                   .init(value: "claude-opus-5-5", label: "claude-opus-5-5"),
                                   .init(value: "claude-haiku-5-5", label: "claude-haiku-5-5")],
                         defaultValue: .string("claude-sonnet-5-5")),
    ]

    static func sample() -> FakeLiveState {
        let voice = LiveConversation(
            id: 21, mode: .voice, status: .active, title: "Live Mode · this morning", agentRoot: "live-mode",
            model: "gpt-realtime-2.1-mini", instructionsSource: "tadasant/tadasant-internal@4f2a9c:artifacts/agent-roots/live-mode/AGENTS.md",
            mcpServers: ["zimmer"]
        )
        let turns: [LiveTurn] = [
            LiveTurn(id: 401, role: .user, source: "spoken", content: "Is the flaky poller test still failing on main?"),
            LiveTurn(id: 402, role: .tool, toolName: "zimmer", zimmerTool: "quick_router",
                     toolOutput: "Started session #1101 — Investigate the flaky transcript poller test"),
            LiveTurn(id: 403, role: .assistant, source: "spoken",
                     content: "I've started a session to look into it. I'll tell you what it finds."),
        ]
        return FakeLiveState(conversations: [21: voice], turns: [21: turns])
    }
}

extension FakeZimmerAPI {
    /// The fake keeps no record of which client spoke: the same one answers for every surface.
    public nonisolated func live(from surface: ClientSource.Surface) -> any LiveAPI { self }

    public func liveAvailability() async throws -> LiveAvailability {
        LiveAvailability(agentRoot: "live-mode", available: true,
                         models: [.text: "gpt-6-luna", .voice: "gpt-realtime-2.1-mini"])
    }

    public func liveConversations() async throws -> LiveOverview {
        let all = liveState.conversations.values.filter { $0.status != .standby }.sorted { $0.id > $1.id }
        return LiveOverview(conversations: all, current: all.first { $0.status.isOpen }?.id)
    }

    public func liveConversations(call: String) async throws -> LiveOverview {
        try await liveConversations()
    }

    public func claimLiveBackgroundResults(_ id: Int, claim: String) async throws -> [LiveBackgroundResult] { [] }

    public func reportLiveBackgroundResults(_ id: Int, claim: String, delivered: [Int]) async throws {}

    public func liveConversation(_ id: Int, afterTurn: Int?) async throws -> LiveConversation {
        guard let conversation = liveState.conversations[id] else { throw ZimmerError.http(status: 404, message: "Live conversation not found") }
        let turns = (liveState.turns[id] ?? []).filter { afterTurn == nil || $0.id > afterTurn! }
        return conversation.with(turns: turns)
    }

    /// As the server: one, reused, seeded from a conversation that was prepared.
    public func liveStandby() async throws -> LiveConversation {
        if let kept = liveState.conversations.values.first(where: { $0.status == .standby }) { return kept }
        guard !liveState.conversations.isEmpty else {
            throw ZimmerError.http(status: 409, message: "There is no earlier conversation to prepare a new one from yet.")
        }
        let id = liveState.nextConversationID
        liveState.nextConversationID += 1
        let kept = LiveConversation(id: id, mode: .voice, status: .standby, title: "Live Mode · now", agentRoot: "live-mode",
                                    model: Self.liveModel(.voice), mcpServers: ["zimmer"])
        liveState.conversations[id] = kept
        liveState.turns[id] = []
        return kept
    }

    public func startLiveConversation(_ mode: LiveMode, standby: Int?, again: Bool) async throws -> LiveConversation {
        // Only the first: the car's drill sees what New shows while Zimmer has not answered it.
        if let hold = liveStartHold {
            liveStartHold = nil
            try await Task.sleep(for: hold)
        }
        let kept = standby.flatMap { liveState.conversations[$0] }
        if let kept, kept.status.isOpen, again || liveState.turns[kept.id]?.isEmpty != false { return kept }
        if again, let kept, kept.status != .standby {
            throw ZimmerError.http(status: 409, message: "That conversation was started and has ended. Start a new one.")
        }
        for (id, conversation) in liveState.conversations where conversation.status.isOpen {
            liveState.conversations[id] = conversation.with(status: .ended)
        }
        if let kept, kept.status == .standby {
            let started = kept.asStarted.with(mode: mode)
            liveState.conversations[kept.id] = started
            return started
        }
        let id = liveState.nextConversationID
        liveState.nextConversationID += 1
        let conversation = LiveConversation(
            id: id, mode: mode, status: .active, title: "Live Mode · now", agentRoot: "live-mode",
            model: Self.liveModel(mode), mcpServers: ["zimmer"]
        )
        liveState.conversations[id] = conversation
        liveState.turns[id] = []
        return conversation
    }

    public func switchLiveConversation(_ id: Int?, from: Int?) async throws -> LiveSwitch {
        let current = liveState.conversations.values.first { $0.status.isOpen }
        let last = liveState.conversations.values.filter { $0.status == .ended }.map(\.id).max()
        guard let id = id ?? last, let target = liveState.conversations[id] else {
            throw ZimmerError.http(status: 404, message: "Live conversation not found")
        }
        if target.status.isOpen { return LiveSwitch(conversation: target, switched: false) }
        guard target.status == .ended else {
            throw ZimmerError.http(status: 409, message: "That conversation failed, so it can't be gone back to. Start a new one.")
        }
        if let from, let current, current.id != from {
            throw ZimmerError.http(status: 409, message: "The current conversation changed. Look again before switching.")
        }
        if let current { liveState.conversations[current.id] = current.with(status: .ended) }
        let reopened = target.with(status: .active, mode: current?.mode)
        liveState.conversations[id] = reopened
        return LiveSwitch(conversation: reopened, switched: true)
    }

    public func finishLiveConversation(_ id: Int) async throws -> LiveConversation {
        guard let conversation = liveState.conversations[id] else { throw ZimmerError.http(status: 404, message: "Live conversation not found") }
        let ended = conversation.with(status: .ended)
        liveState.conversations[id] = ended
        return ended
    }

    public func setLiveMode(_ id: Int, mode: LiveMode) async throws -> LiveConversation {
        guard let conversation = liveState.conversations[id], conversation.status.isOpen else {
            throw ZimmerError.http(status: 409, message: "This conversation has ended. Start a new one.")
        }
        let switched = conversation.with(mode: mode)
        liveState.conversations[id] = switched
        return switched
    }

    static func liveModel(_ mode: LiveMode) -> String { mode == .voice ? "gpt-realtime-2.1-mini" : "gpt-6-luna" }

    /// Answers at once, as the reply job would a moment later: a delegation for anything that
    /// sounds like work, a short answer otherwise.
    public func sendLiveMessage(_ id: Int, content: String) async throws -> LiveTurn {
        guard let conversation = liveState.conversations[id], conversation.status.isOpen else {
            throw ZimmerError.http(status: 409, message: "This conversation has ended. Start a new one.")
        }
        guard conversation.mode == .text else { throw ZimmerError.http(status: 422, message: "Voice is on for this conversation. Turn it off to type.") }
        let user = appendLiveTurn(id, LiveTurn(id: 0, role: .user, source: "typed", content: content))
        if content.lowercased().contains("look into") || content.lowercased().contains("fix") {
            _ = appendLiveTurn(id, LiveTurn(id: 0, role: .tool, toolName: "zimmer", zimmerTool: "quick_router", toolOutput: "Started session #1102"))
            _ = appendLiveTurn(id, LiveTurn(id: 0, role: .assistant, content: "Started a session on that. I'll check back when it has something."))
        } else {
            _ = appendLiveTurn(id, LiveTurn(id: 0, role: .assistant, content: "Got it."))
        }
        return user
    }

    /// As the server: `gpt_live_claude` when the settings pick it (this app can run it), else a
    /// Realtime secret. `livekit_claude` falls back, saying why.
    public func liveCallGrant(_ id: Int, engines: [String]) async throws -> LiveCallGrant {
        guard liveState.conversations[id]?.mode == .voice else { throw ZimmerError.http(status: 409, message: "Voice is off for this conversation. Turn it on first.") }
        // Only the first: a call held on Connecting… while its screen is driven, and every call
        // after it fails as fast as ever.
        if let hold = liveSecretHold {
            liveSecretHold = nil
            try await Task.sleep(for: hold)
        }
        let requested = liveState.settingOverrides["voice_engine"]?.string ?? LiveVoiceEngine.realtime
        if requested == LiveVoiceEngine.gptLive, engines.contains(requested) {
            return LiveCallGrant(engine: .gptLive, choice: LiveEngineChoice(engine: requested, requested: requested), model: "gpt-live-1.1")
        }
        let secret = LiveClientSecret(clientSecret: "ek_fixture", model: "gpt-realtime-2.1-mini",
                                      websocketURL: URL(string: "wss://realtime.invalid/v1/realtime?model=gpt-realtime-2.1-mini")!)
        let fallback = requested == LiveVoiceEngine.realtime ? nil
            : engines.contains(requested) || requested != LiveVoiceEngine.gptLive ? "the LiveKit engine is not built yet"
            : "this client cannot run gpt_live_claude"
        return LiveCallGrant(engine: .realtime(secret), choice: LiveEngineChoice(engine: LiveVoiceEngine.realtime, requested: requested, fallbackReason: fallback),
                             model: secret.model)
    }

    /// The fixture has no OpenAI behind it: the answer is an SDP no connection can be made with.
    public func startGptLiveSession(_ id: Int, sdp: String, standby: Bool) async throws -> GptLiveAnswer {
        guard liveState.settingOverrides["voice_engine"]?.string == LiveVoiceEngine.gptLive else {
            throw ZimmerError.http(status: 409, message: "This call is not running on gpt_live_claude. Start the call again.")
        }
        return GptLiveAnswer(sessionID: "sess_fixture", sdp: "v=0\r\n", model: "gpt-live-1.1")
    }

    public func answerLiveDelegation(_ id: Int, delegationID: String, pendingUserText: String) async throws -> LiveDelegation {
        liveState.delegations.append(delegationID)
        return LiveDelegation(chunks: ["Two sessions are running."])
    }

    public func reportLiveUsage(_ id: Int, events: [LiveUsageEvent]) async throws {
        liveState.usageEvents += events
    }

    /// The voice-engine ledger rows reported.
    public var usageEvents: [LiveUsageEvent] { liveState.usageEvents }

    /// As the server: refused on a conversation that is neither active nor kept ready;
    /// changes nothing on the conversation, and is counted so a test can see it happened. A
    /// GPT-Live hold bills, so it is refused (409) until paid standby is turned on (`allowPaidStandby`),
    /// as the server refuses it by default: every test and fixture run takes the path a phone on
    /// production's default settings takes.
    public func livePrewarmGrant(_ id: Int) async throws -> LiveCallGrant {
        guard [.active, .standby].contains(liveState.conversations[id]?.status) else {
            throw ZimmerError.http(status: 409, message: "This conversation has ended. Start a new one.")
        }
        if liveState.settingOverrides["voice_engine"]?.string == LiveVoiceEngine.gptLive {
            guard liveState.paidStandby else {
                throw ZimmerError.http(status: 409, message: "Paid standby is off (its daily cap is 0).")
            }
            liveState.prewarmMints += 1
            return LiveCallGrant(engine: .gptLive, choice: LiveEngineChoice(engine: LiveVoiceEngine.gptLive, requested: LiveVoiceEngine.gptLive), model: "gpt-live-1.1")
        }
        liveState.prewarmMints += 1
        let secret = LiveClientSecret(clientSecret: "ek_fixture_warm", model: "gpt-realtime-2.1-mini",
                                      websocketURL: URL(string: "wss://realtime.invalid/v1/realtime?model=gpt-realtime-2.1-mini")!, listening: "always")
        return LiveCallGrant(engine: .realtime(secret), model: secret.model)
    }

    /// Turn paid standby on, as raising the Live setting above 0 does on the server.
    public func allowPaidStandby() {
        liveState.paidStandby = true
    }

    /// How many standby connections were granted.
    public var prewarmMints: Int { liveState.prewarmMints }

    public func reportLiveTelemetry(_ batch: LiveTelemetryBatch) async throws -> LiveTelemetryAnswer {
        liveState.telemetryBatches.append(batch)
        return LiveTelemetryAnswer(accepted: batch.events.count, telemetry: "debug")
    }

    public func relayLiveToolCall(_ id: Int, name: String, arguments: String, callID: String) async throws -> LiveToolResult {
        _ = appendLiveTurn(id, LiveTurn(id: 0, role: .tool, toolName: name, toolOutput: "ok"))
        return LiveToolResult(output: "ok")
    }

    public func recordLiveTurn(_ id: Int, role: LiveTurn.Role, content: String, gated: Bool) async throws -> LiveHeard {
        _ = appendLiveTurn(id, LiveTurn(id: 0, role: role, source: "spoken", content: content))
        return LiveHeard(respond: true)
    }

    public func liveSessionUpdate(_ id: Int, recordingModel model: String?) async throws -> JSONValue {
        guard liveState.conversations[id]?.status == .active else { throw ZimmerError.http(status: 409, message: "This conversation is not active.") }
        let speed = liveState.settingOverrides["voice_speed"] ?? .number(1.0)
        return .object(["type": .string("realtime"), "audio": .object(["output": .object(["speed": speed])])])
    }

    public func liveSettings() async throws -> LiveSettings {
        liveSettingsPayload()
    }

    /// The server's rules, in small: an unknown key or a choice not offered is refused with
    /// nothing saved, a number is clamped to its range, `""` or `"default"` puts a setting back.
    public func updateLiveSettings(_ changes: [String: JSONValue]) async throws -> LiveSettings {
        var overrides = liveState.settingOverrides
        var guidance = liveState.guidance
        var problems: [String] = []
        for (key, value) in changes {
            switch key {
            case "guidance":
                guidance = value.liveSettingText.trimmingCharacters(in: .whitespacesAndNewlines)
            case "append_guidance":
                let line = value.liveSettingText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.isEmpty { guidance = guidance.isEmpty ? line : guidance + "\n" + line }
            default:
                guard let field = FakeLiveState.settingFields.first(where: { $0.key == key }) else {
                    problems.append("\(key) is not a Live setting.")
                    continue
                }
                let text = value.liveSettingText
                if text.isEmpty || text == "default" {
                    overrides[key] = nil
                } else if field.type == .choice {
                    if field.options.contains(where: { $0.value == text }) { overrides[key] = .string(text) }
                    else { problems.append("\(text) is not a choice for \(field.label).") }
                } else if var number = value.number {
                    if let low = field.min { number = Swift.max(low, number) }
                    if let high = field.max { number = Swift.min(high, number) }
                    overrides[key] = .number(field.type == .integer ? number.rounded() : number)
                } else {
                    problems.append("\(field.label) takes a number.")
                }
            }
        }
        guard problems.isEmpty else { throw ZimmerError.http(status: 422, message: problems.joined(separator: " ")) }
        return recordSettings(overrides: overrides, guidance: guidance)
    }

    public func resetLiveSettings() async throws -> LiveSettings {
        recordSettings(overrides: [:], guidance: liveState.guidance)
    }

    public func restoreLiveGuidance(changeID: Int) async throws -> LiveSettings {
        guard let change = liveState.settingsHistory.first(where: { $0.id == changeID }) else {
            throw ZimmerError.http(status: 404, message: "Settings change not found")
        }
        guard let diff = change.changes["guidance"] else {
            throw ZimmerError.http(status: 422, message: "That edit did not touch the guidance")
        }
        return recordSettings(overrides: liveState.settingOverrides, guidance: diff.before?.liveSettingText ?? "")
    }

    private func effectiveSetting(_ key: String, in overrides: [String: JSONValue]) -> JSONValue {
        overrides[key] ?? FakeLiveState.settingFields.first { $0.key == key }?.defaultValue ?? .null
    }

    /// Saves what changed as one history entry, a person's, and answers as a write does.
    private func recordSettings(overrides: [String: JSONValue], guidance: String) -> LiveSettings {
        var diff: [String: LiveSettingChange.Diff] = [:]
        for field in FakeLiveState.settingFields {
            let before = effectiveSetting(field.key, in: liveState.settingOverrides)
            let after = effectiveSetting(field.key, in: overrides)
            if before != after { diff[field.key] = LiveSettingChange.Diff(before: before, after: after) }
        }
        if guidance != liveState.guidance { diff["guidance"] = LiveSettingChange.Diff(before: .string(liveState.guidance), after: .string(guidance)) }
        guard !diff.isEmpty else { return liveSettingsPayload(changed: false, summary: "Nothing changed.") }
        liveState.settingOverrides = overrides
        liveState.guidance = guidance
        let change = LiveSettingChange(id: liveState.nextSettingChangeID, actorKind: "human", actor: "the iOS app",
                                       changes: diff, createdAt: Date())
        liveState.nextSettingChangeID += 1
        liveState.settingsHistory.insert(change, at: 0)
        return liveSettingsPayload(changed: true, summary: "Changed \(change.keys.joined(separator: ", ")).")
    }

    private func liveSettingsPayload(changed: Bool? = nil, summary: String? = nil) -> LiveSettings {
        let fields = FakeLiveState.settingFields
        var settings: [String: JSONValue] = [:]
        for field in fields { settings[field.key] = effectiveSetting(field.key, in: liveState.settingOverrides) }
        return LiveSettings(settings: settings, overrides: liveState.settingOverrides.keys.sorted(), guidance: liveState.guidance,
                            updatedAt: liveState.settingsHistory.first?.createdAt,
                            updatedBy: liveState.settingsHistory.first.map { "\($0.actorKind):\($0.actor)" },
                            fields: fields, history: liveState.settingsHistory, changed: changed, summary: summary)
    }

    private func appendLiveTurn(_ id: Int, _ turn: LiveTurn) -> LiveTurn {
        let numbered = LiveTurn(id: liveState.nextTurnID, role: turn.role, source: turn.source, content: turn.content,
                                toolName: turn.toolName, zimmerTool: turn.zimmerTool, toolOutput: turn.toolOutput, toolError: turn.toolError)
        liveState.nextTurnID += 1
        liveState.turns[id, default: []].append(numbered)
        return numbered
    }
}

extension LiveConversation {
    func with(status: Status? = nil, mode: LiveMode? = nil, turns: [LiveTurn]? = nil) -> LiveConversation {
        LiveConversation(id: id, mode: mode ?? self.mode, status: status ?? self.status, title: title, agentRoot: agentRoot,
                         model: mode.map(FakeZimmerAPI.liveModel) ?? model,
                         instructionsSource: instructionsSource, mcpServers: mcpServers, responding: responding,
                         reopenable: (status ?? self.status) == .ended, errorMessage: errorMessage, lastActivityAt: lastActivityAt,
                         turns: turns ?? self.turns)
    }
}
