import OSLog
import SwiftUI
import ZimmerKit

/// A conversation to open, and whether to turn voice on and start the call as it opens.
struct LiveDestination: Hashable {
    let id: Int
    var voice = false
    /// The conversation, when it is known before its screen opens: shown from the first frame.
    var known: LiveConversation?

    static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.voice == b.voice }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(voice)
    }
}

/// Live Mode — the app's side of `/live`. The session list's waveform button opens it straight
/// into the current conversation with voice on (a new one, voice on, when none is open); Back
/// leads here. There is one current conversation: Resume opens it, New starts a fresh one (and
/// ends the old). See docs/sessions/live.md.
struct LiveHomeView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var call = LiveCall.shared
    @State private var availability: LiveAvailability?
    @State private var overview = LiveOverview(conversations: [], current: nil)
    @State private var path: [LiveDestination] = []
    @State private var error: String?
    @State private var starting = false
    @State private var showingSettings = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let error {
                    Text(error).foregroundStyle(.red).accessibilityIdentifier("live.error")
                }
                if let availability { liveSection(availability) }
                if !overview.conversations.isEmpty {
                    Section("Recent conversations") {
                        ForEach(overview.conversations) { conversation in
                            NavigationLink(value: LiveDestination(id: conversation.id)) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(conversation.title).font(.subheadline).lineLimit(1)
                                    Text("\(conversation.mode.label) · \(conversation.status.rawValue.capitalized)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("live.recent.\(conversation.id)")
                        }
                    }
                }
            }
            .navigationTitle("Live")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("live.done")
                }
                ToolbarItem(placement: .primaryAction) {
                    LiveSettingsButton { showingSettings = true }
                }
            }
            .sheet(isPresented: $showingSettings) {
                NavigationStack { LiveSettingsView(api: model.api) }
            }
            .navigationDestination(for: LiveDestination.self) { destination in
                // Its own state for each conversation. New conversation replaces the path's only
                // entry, and SwiftUI would otherwise keep the one view and its turns: a read of the
                // old thread that starts after the new thread's first read asks for every turn,
                // and the fresh conversation shows the old one's turns from then on.
                LiveConversationView(id: destination.id, api: model.api, startsVoice: destination.voice,
                                     known: destination.known) { replacement in
                    // Only the thread on screen moves the screen. A thread that is no longer there
                    // can still ask: its conversation ended elsewhere, and the read that found the
                    // current one came back after Back had left it for the list. Moving then would
                    // undo the Back. It also drops the second ask of one move (the button, and the
                    // call moving): the first has already moved the screen.
                    guard path.last?.id == destination.id, replacement.id != destination.id else { return }
                    // In place, with no push: a Back made while a push is still finishing can be
                    // dropped (limitations.md, "CarPlay's host can stop answering in the drill"),
                    // and a thread that follows its call is followed by whoever is already
                    // reaching for Back (the CarPlay drill's Back, in
                    // [run 48184539800, attempt 2](https://github.com/tadasant/zimmer/actions/runs/48184539800/attempts/2),
                    // landed on the thread that had just replaced it and never left it).
                    var instantly = Transaction()
                    instantly.disablesAnimations = true
                    withTransaction(instantly) { path = [replacement] }
                }
                    .id(destination.id)
            }
            .task {
                await load()
                await landIfAsked()
            }
            .refreshable { await load() }
            .onAppear {
                if let id = model.fixtureLiveConversation {
                    model.fixtureLiveConversation = nil
                    path = [LiveDestination(id: id)]
                }
            }
        }
        .onChange(of: path, initial: true) { old, path in
            model.liveThreadOnScreen = path.last?.id
            Self.notePath(from: old, to: path)
            // Back to the list: read it again, since the conversation it was left on may have
            // ended and another become current while it was out of sight.
            if path.isEmpty, !old.isEmpty { Task { await load() } }
        }
        // Standby (`LiveWarmKeeper`): a connection held for New and one for Talk while Live is on
        // screen, on a conversation with voice on.
        .onAppear { LiveWarmKeeper.shared.phoneOpened() }
        .onDisappear { LiveWarmKeeper.shared.phoneClosed() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { LiveWarmKeeper.shared.phoneClosed() }
            if phase == .active { LiveWarmKeeper.shared.phoneOpened() }
        }
        // A call the car left on the phone. Voice stays out of it: the thread opens on the
        // call as it is, and neither `setLiveMode` nor `call.start` runs.
        .onChange(of: model.liveLanding, initial: true) { _, conversation in
            guard let conversation else { return }
            model.liveLanding = nil
            var instantly = Transaction()
            instantly.disablesAnimations = true
            withTransaction(instantly) { path = [LiveDestination(id: conversation)] }
        }
    }

    private static let log = Logger(subsystem: "com.tadasant.zimmer", category: "live")

    /// Every move of Live's screen, in the app log and the CarPlay drill's record: which thread
    /// is up, or the list. A Back that never reached the path and a thread pushed back over the
    /// list look the same on screen, and only this tells them apart.
    private static func notePath(from old: [LiveDestination], to new: [LiveDestination]) {
        guard old != new else { return }
        func ids(_ path: [LiveDestination]) -> String { "[" + path.map { String($0.id) }.joined(separator: ",") + "]" }
        let line = "live path \(ids(old)) -> \(ids(new))"
        log.notice("\(line, privacy: .public)")
        #if DEBUG
        CarPlayDrillRecord.note(line)
        #endif
    }

    @ViewBuilder
    private func liveSection(_ availability: LiveAvailability) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label(availability.label, systemImage: "text.bubble").font(.headline)
                Text("One continuous conversation with Zimmer. Type, or turn voice on and talk; slow work becomes a background session.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Text(([availability.agentRoot] + LiveMode.allCases.compactMap { availability.models[$0] }).joined(separator: " · "))
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                ForEach(availability.reasons, id: \.self) { reason in
                    Text(reason).font(.caption).foregroundStyle(.orange)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("live.mode")
            if let current = overview.current {
                NavigationLink(value: LiveDestination(id: current)) {
                    Label(call.isActive(for: current) ? "Back to the call" : "Resume conversation", systemImage: "arrow.uturn.forward")
                }
                .accessibilityIdentifier("live.resume")
            }
            Button {
                Task { await start() }
            } label: {
                Label(starting ? "Starting…" : "New conversation", systemImage: "plus.circle")
            }
            .disabled(!availability.available || starting)
            .accessibilityIdentifier("live.start")
        }
    }

    private func load() async {
        do {
            let api = model.api
            async let availability = api.liveAvailability()
            async let overview = api.liveConversations()
            self.availability = try await availability
            self.overview = try await overview
            error = nil
        } catch {
            self.error = (error as? ZimmerError)?.userMessage ?? "Couldn't reach Zimmer."
        }
    }

    /// Opened by the waveform button: into the current conversation with voice on, or a new one
    /// started with voice on when none is open. Without a current conversation and with Live Mode
    /// unavailable, or when Zimmer could not be read, it stays here, where the reason shows.
    private func landIfAsked() async {
        guard model.liveLandsInVoice else { return }
        model.liveLandsInVoice = false
        guard error == nil else { return }
        var instantly = Transaction()
        instantly.disablesAnimations = true
        if let current = overview.current {
            withTransaction(instantly) { path = [LiveDestination(id: current, voice: true)] }
        } else if availability?.available == true {
            await start(.voice, animated: false)
        }
    }

    private func start(_ mode: LiveMode = .text, animated: Bool = true) async {
        starting = true
        defer { starting = false }
        call.askedForNew()
        do {
            let conversation = try await model.api.startLiveConversation(mode)
            var transaction = Transaction()
            transaction.disablesAnimations = !animated
            withTransaction(transaction) { path = [LiveDestination(id: conversation.id, voice: mode == .voice, known: conversation)] }
            await load()
        } catch {
            self.error = (error as? ZimmerError)?.userMessage ?? "Couldn't start the conversation."
        }
    }
}

/// One live conversation's thread: what was said or typed, each tool call collapsed to a line,
/// and the composer with Enable voice (typed) or the call controls with Type instead (voice on).
/// Reads new turns every two seconds while open, as the session page reads its conversation.
/// New conversation is on the toolbar: it and its confirmation are the two taps to a fresh one.
struct LiveConversationView: View {
    let id: Int
    let api: ZimmerAPI
    /// Turn voice on and start the call as the thread opens: the waveform button's landing.
    var startsVoice = false
    /// The conversation as its screen opens, when the one opening it had it already.
    var known: LiveConversation?
    /// Another conversation takes this one's place: New conversation, the call moving, or this
    /// one ending with another current.
    var replaced: (LiveDestination) -> Void = { _ in }

    @ObservedObject private var call = LiveCall.shared
    @State private var conversation: LiveConversation?
    @State private var turns: [LiveTurn] = []
    @State private var draft = ""
    @State private var sending = false
    @State private var error: String?
    @State private var confirmingNew = false
    @State private var showingSettings = false
    @State private var switching = false
    /// The thread `startsVoice` was acted on for; coming back to it does not turn voice on again.
    @State private var landedIn: Int?
    /// The landing started this thread's call, and it has not connected yet.
    @State private var landingCall = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if let conversation { header(conversation) }
                        if turns.isEmpty, conversation != nil {
                            Text(conversation?.mode == .voice ? "Press Talk and say what you need." : "Say what you need, or turn voice on and talk. Anything slow becomes a background session.")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).padding(.vertical, 24)
                        }
                        ForEach(turns) { turn in
                            LiveTurnRow(turn: turn).id(turn.id)
                        }
                    }
                    .padding()
                }
                .onChange(of: turns.last?.id) { _, last in
                    if let last { withAnimation { proxy.scrollTo(last, anchor: .bottom) } }
                }
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(.red).padding(.horizontal).accessibilityIdentifier("live.conversation.error")
            }
            if let conversation, conversation.status.isOpen {
                Divider()
                // A call this phone holds keeps its controls even if voice was turned off elsewhere:
                // the microphone is still open until it hangs up.
                if conversation.mode == .voice || call.isActive(for: conversation.id) {
                    voiceControls(conversation)
                } else {
                    composer(conversation)
                }
            } else if let conversation, conversation.reopenable {
                Divider()
                Button { Task { await goBack() } } label: {
                    Label(switching ? "Going back…" : "Go back to this conversation", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(.borderedProminent)
                .disabled(switching)
                .padding()
                .accessibilityIdentifier("live.conversation.reopen")
            }
        }
        .navigationTitle("Live Mode")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                LiveSettingsButton { showingSettings = true }
            }
            if let conversation {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { confirmingNew = true } label: { Image(systemName: "square.and.pencil") }
                        .accessibilityLabel("New conversation")
                        .accessibilityIdentifier("live.conversation.new")
                    if conversation.status.isOpen {
                        Menu {
                            Button(role: .destructive) { Task { await finish() } } label: { Label("End conversation", systemImage: "stop.circle") }
                        } label: { Image(systemName: "ellipsis.circle") }
                        .accessibilityIdentifier("live.conversation.menu")
                    }
                }
            }
        }
        .confirmationDialog(conversation?.status.isOpen == false ? "Start a new conversation?" : "End this conversation and start a new one?",
                            isPresented: $confirmingNew, titleVisibility: .visible) {
            Button("Start new conversation") { Task { await startNew() } }
        }
        .sheet(isPresented: $showingSettings) {
            NavigationStack { LiveSettingsView(api: api) }
        }
        .task(id: id) {
            if conversation == nil { conversation = known }
            await landInVoice()
            await poll()
        }
        // Back or Done before the landing's call connected: the call was the landing's, not
        // asked for, so it does not go on with the screen gone. A connected call carries on, as
        // any call does, and the Live list offers Back to the call.
        .onDisappear {
            if landingCall, call.isActive(for: id), call.state == .connecting { call.hangUp() }
            landingCall = false
        }
        .onChange(of: call.activity) { _, _ in Task { await readNew() } }
        // The call this thread was showing moved to another conversation: the screen goes with it.
        .onChange(of: call.conversationID) { old, new in
            if old == id, let new, new != id, call.isActive { replaced(LiveDestination(id: new)) }
        }
        // It ended elsewhere with another conversation current: a screen left here could only read.
        .onChange(of: conversation?.status) { old, new in
            if old?.isOpen == true, new == .ended { Task { await followCurrent() } }
        }
    }

    private func header(_ conversation: LiveConversation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(conversation.title).font(.headline).lineLimit(1)
                Spacer()
                if conversation.status.isOpen {
                    Label(conversation.mode == .voice ? "Voice on" : "Typing", systemImage: conversation.mode == .voice ? "waveform" : "keyboard")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(Color.indigo.opacity(conversation.mode == .voice ? 0.15 : 0.06), in: Capsule())
                        .accessibilityIdentifier("live.mode.\(conversation.mode.rawValue)")
                }
                Text(conversation.status.rawValue.capitalized)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(conversation.status == .active ? Color.green.opacity(0.15) : Color.gray.opacity(0.15), in: Capsule())
                    .accessibilityIdentifier("live.status")
            }
            Text("\(conversation.agentRoot) · \(conversation.model)").font(.caption.monospaced()).foregroundStyle(.secondary)
            if !conversation.mcpServers.isEmpty {
                Text(conversation.mcpServers.joined(separator: " · ")).font(.caption.monospaced()).foregroundStyle(.indigo)
            }
            if conversation.status == .preparing {
                Text("Reading \(conversation.agentRoot)'s AGENTS.md…").font(.caption).foregroundStyle(.orange)
            }
            if let message = conversation.errorMessage, !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(conversation.status == .failed ? .red : .orange)
            }
            if conversation.responding {
                Text("Thinking…").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private func composer(_ conversation: LiveConversation) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button {
                Task { await enableVoice() }
            } label: {
                Image(systemName: "waveform.circle").font(.title2)
            }
            .disabled(switching)
            .accessibilityLabel("Enable voice")
            .accessibilityIdentifier("live.voice.enable")
            TextField("Message Live Mode…", text: $draft, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...5)
                .accessibilityIdentifier("live.composer")
            Button {
                Task { await send() }
            } label: {
                Image(systemName: "arrow.up.circle.fill").font(.title2)
            }
            .disabled(sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityLabel("Send")
            .accessibilityIdentifier("live.send")
        }
        .padding()
    }

    private func voiceControls(_ conversation: LiveConversation) -> some View {
        let mine = call.isActive(for: conversation.id)
        return VStack(spacing: 8) {
            if mine {
                Text(call.microphoneLost ? "Waiting for the microphone…" : call.state.label(muted: call.muted)).font(.subheadline).foregroundStyle(.secondary).accessibilityIdentifier("live.call.state")
                if call.engine == LiveVoiceEngine.gptLive {
                    Text("GPT-Live voice · Claude reasoning").font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("live.call.engine")
                }
            }
            // Why the engine the settings chose is not the one answering, or how close it is to its cap.
            if let note = call.engineNote, call.conversationID == conversation.id {
                Text(note).font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center).accessibilityIdentifier("live.call.engine-note")
            }
            // OpenAI's errors show during the call too, not only once it has ended.
            if let message = call.lastError, call.conversationID == conversation.id {
                Text(message).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("live.call.error")
            }
            HStack(spacing: 16) {
                if mine {
                    Button { call.toggleMute() } label: {
                        Label(call.muted ? "Unmute" : "Mute", systemImage: call.muted ? "mic.slash" : "mic")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("live.mute")
                }
                Button {
                    if mine { call.hangUp() } else { Task { await call.start(conversation.id, warm: true) } }
                } label: {
                    Label(mine ? "Hang up" : "Talk", systemImage: mine ? "phone.down.fill" : "waveform")
                        .frame(minWidth: 120)
                }
                .buttonStyle(.borderedProminent)
                .tint(mine ? .red : .indigo)
                .accessibilityIdentifier("live.talk")
                Button {
                    Task { await disableVoice() }
                } label: {
                    Label("Type instead", systemImage: "keyboard")
                }
                .buttonStyle(.bordered)
                .disabled(switching)
                .accessibilityIdentifier("live.voice.disable")
            }
            Text("Your phone talks to OpenAI directly; Zimmer runs the tools.").font(.caption2).foregroundStyle(.secondary)
        }
        .padding()
    }

    // MARK: - Loading

    private func poll() async {
        await readAll()
        while !Task.isCancelled {
            // A cancelled sleep throws: stop there rather than read once more for a screen that is gone.
            guard (try? await Task.sleep(for: .seconds(2))) != nil else { break }
            await readNew()
        }
    }

    private func readAll() async {
        do {
            let fresh = try await api.liveConversation(id, afterTurn: nil)
            conversation = seen(fresh)
            turns = fresh.turns ?? []
            error = nil
        } catch {
            self.error = (error as? ZimmerError)?.userMessage ?? "Couldn't reach Zimmer."
        }
    }

    private func readNew() async {
        guard conversation != nil else { return await readAll() }
        do {
            let fresh = try await api.liveConversation(id, afterTurn: turns.last?.id ?? 0)
            conversation = seen(fresh)
            let known = Set(turns.map(\.id))
            turns += (fresh.turns ?? []).filter { !known.contains($0.id) }
            turns.sort { $0.id < $1.id }
            error = nil
        } catch {
            self.error = (error as? ZimmerError)?.userMessage ?? "Couldn't reach Zimmer."
        }
    }

    /// A call begun from standby is up before Zimmer has made its conversation the open one.
    private func seen(_ fresh: LiveConversation) -> LiveConversation {
        call.isActive(for: id) ? fresh.asStarted : fresh
    }

    /// The composer lets the words go at the tap; a send the server refuses puts them back.
    private func send() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        sending = true
        defer { sending = false }
        do {
            _ = try await api.sendLiveMessage(id, content: text)
            await readNew()
        } catch {
            draft = draft.isEmpty ? text : text + "\n" + draft
            self.error = (error as? ZimmerError)?.userMessage ?? "Couldn't send that."
        }
    }

    /// One press: LiveCall turns voice on for the conversation, then opens the call.
    private func enableVoice() async {
        switching = true
        defer { switching = false }
        await call.start(id)
        await readNew()
        if let message = call.lastError, call.conversationID == id, !call.isActive { self.error = message }
    }

    /// The waveform button's landing: voice on before the thread is first read, so it opens on the
    /// call controls, then the call, started alongside the reads. The microphone prompt (the first
    /// time) or a refusal shows on the call controls, and Type instead stays one tap away. A debug
    /// fixture run turns voice on only: a simulator has no OpenAI to call, and the prompt would
    /// cover the screen under test.
    private func landInVoice() async {
        guard startsVoice, landedIn != id else { return }
        landedIn = id
        // A conversation just made with voice on has nothing to turn on.
        if conversation?.mode != .voice || known == nil {
            do {
                conversation = try await api.setLiveMode(id, mode: .voice)
            } catch {
                self.error = (error as? ZimmerError)?.userMessage ?? "Couldn't turn voice on."
                return
            }
        }
        guard !AppEnvironment.shared.isFixture else { return }
        landingCall = true
        Task {
            await call.start(id, voiceIsOn: true)
            landingCall = false
            await readNew()
        }
    }

    private func disableVoice() async {
        switching = true
        defer { switching = false }
        if call.isActive(for: id) { call.hangUp() }
        do {
            conversation = try await api.setLiveMode(id, mode: .text)
            error = nil
        } catch {
            self.error = (error as? ZimmerError)?.userMessage ?? "Couldn't turn voice off."
        }
    }

    private func finish() async {
        if call.isActive(for: id) { call.hangUp() }
        do {
            conversation = try await api.finishLiveConversation(id)
        } catch {
            self.error = (error as? ZimmerError)?.userMessage ?? "Couldn't end the conversation."
        }
    }

    private func followCurrent() async {
        guard let current = try? await api.liveConversations().current, current != id else { return }
        replaced(LiveDestination(id: current))
    }

    /// This one becomes the current conversation, ending whichever is open. A call up on that one
    /// moves here with it; a screen that is stale by now is told so (409) rather than ending
    /// something it cannot see.
    private func goBack() async {
        switching = true
        defer { switching = false }
        do {
            let current = try await api.liveConversations().current
            conversation = try await api.switchLiveConversation(id, from: current ?? 0).conversation
            error = nil
            await call.reattach(to: id)
        } catch {
            self.error = (error as? ZimmerError)?.userMessage ?? "Couldn't go back to that conversation."
        }
    }

    /// Fresh, in the mode this one is in: voice on, with its call started, if voice is on here.
    /// With a connection in standby for it, the call begins and this screen goes to it at once.
    private func startNew() async {
        if call.isActive(for: id) { call.hangUp() }
        call.askedForNew()
        let mode = conversation?.mode ?? .text
        if mode == .voice, let standby = call.startFromStandby(from: .ios) {
            replaced(LiveDestination(id: standby.conversation.id, known: standby.conversation))
            await standby.connect()
            return
        }
        do {
            let fresh = try await api.startLiveConversation(mode)
            replaced(LiveDestination(id: fresh.id, voice: mode == .voice, known: fresh))
        } catch {
            self.error = (error as? ZimmerError)?.userMessage ?? "Couldn't start a new conversation."
        }
    }
}

/// One turn: a bubble for what was said, a single line for a tool call (expandable to its output).
struct LiveTurnRow: View {
    let turn: LiveTurn
    @State private var expanded = false

    var body: some View {
        switch turn.role {
        case .tool:
            VStack(alignment: .leading, spacing: 4) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2)
                        Text(turn.toolLabel).font(.caption.monospaced())
                        if turn.toolError { Text("failed").font(.caption).foregroundStyle(.red) }
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                if expanded, let output = turn.toolOutput {
                    Text(output).font(.caption2.monospaced()).textSelection(.enabled).lineLimit(30)
                }
            }
            .padding(8)
            .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityIdentifier("live.turn.\(turn.id)")
        case .user, .assistant:
            let mine = turn.role == .user
            HStack {
                if mine { Spacer(minLength: 40) }
                VStack(alignment: mine ? .trailing : .leading, spacing: 2) {
                    Text(turn.content ?? "")
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .foregroundStyle(mine ? .white : .primary)
                        .background(mine ? Color.indigo : Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                        .textSelection(.enabled)
                    if turn.source == "spoken" {
                        Text("spoken").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if !mine { Spacer(minLength: 40) }
            }
            .accessibilityIdentifier("live.turn.\(turn.id)")
        }
    }
}

/// The gear on the Live screens, which opens the Live settings.
struct LiveSettingsButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "gearshape")
        }
        .accessibilityLabel("Live settings")
        .accessibilityIdentifier("live-settings")
    }
}

/// The Live settings and the Live mode guidance — the app's side of `/live/settings`. One set for
/// the whole deployment: the models, voice, speaking speed and turn detection every live
/// conversation runs on, and the free text appended to the live model's instructions. Save sends
/// only the fields edited here, so a change the live agent made meanwhile is not undone; an open
/// voice call is then brought up to what it can take mid-call. Opened from the gear on the
/// Live screens, as a sheet, and from the app's Settings, pushed, so it can be read and changed
/// without entering Live Mode. See docs/sessions/live.md.
struct LiveSettingsView: View {
    let api: ZimmerAPI
    /// A sheet's Done. Pushed from Settings, the navigation bar's Back is the way out instead.
    var showsDone = true

    @Environment(\.dismiss) private var dismiss
    @State private var settings: LiveSettings?
    /// What was edited, by key, as text; "" puts the setting back to its default.
    @State private var edits: [String: String] = [:]
    @State private var guidance = ""
    @State private var error: String?
    @State private var notice: String?
    @State private var saving = false
    @State private var confirmingReset = false

    var body: some View {
        Form {
            if let error {
                Text(error).foregroundStyle(.red).accessibilityIdentifier("live-settings.error")
            }
            if let notice {
                Text(notice).font(.subheadline).foregroundStyle(.secondary).accessibilityIdentifier("live-settings.notice")
            }
            if let settings {
                fieldSection("Typed turns", path: "text", settings)
                fieldSection("Voice", path: "voice", settings)
                fieldSection("Voice engine", path: "engine", settings)
                guidanceSection(settings)
                Section {
                    Button("Reset settings to defaults", role: .destructive) { confirmingReset = true }
                        .disabled(saving || settings.overrides.isEmpty)
                        .accessibilityIdentifier("live-settings.reset")
                } footer: {
                    Text("Puts every setting back to its default. The guidance is kept.")
                }
                historySection(settings)
            } else if error == nil {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .accessibilityIdentifier("live-settings-view")
        .navigationTitle("Live settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDone {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.accessibilityIdentifier("live-settings.done")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(saving ? "Saving…" : "Save") { Task { await save() } }
                    .disabled(saving || pendingChanges.isEmpty)
                    .accessibilityIdentifier("live-settings.save")
            }
        }
        .confirmationDialog("Put every Live setting back to its default?", isPresented: $confirmingReset, titleVisibility: .visible) {
            Button("Reset settings", role: .destructive) { Task { await reset() } }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    // MARK: - Sections

    @ViewBuilder
    private func fieldSection(_ title: String, path: String, _ settings: LiveSettings) -> some View {
        let fields = settings.fields(on: path)
        if !fields.isEmpty {
            Section(title) {
                ForEach(fields) { field in
                    fieldRow(field, settings)
                }
            }
        }
    }

    private func fieldRow(_ field: LiveSettingField, _ settings: LiveSettings) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if field.type == .choice && !field.options.isEmpty {
                Picker(field.label, selection: binding(field, settings)) {
                    Text("Default (\(defaultText(field)))").tag("")
                    ForEach(field.options, id: \.value) { option in
                        Text(option.label).tag(option.value)
                    }
                }
                .accessibilityIdentifier("live-settings.field.\(field.key)")
            } else {
                HStack {
                    Text(field.label)
                    Spacer()
                    TextField("Default (\(defaultText(field)))", text: binding(field, settings))
                        .keyboardType(field.type == .integer ? .numberPad : .decimalPad)
                        .multilineTextAlignment(.trailing)
                        .accessibilityIdentifier("live-settings.field.\(field.key)")
                }
                HStack {
                    if let range = rangeText(field) {
                        Text(range).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Use default") { edits[field.key] = "" }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .disabled(binding(field, settings).wrappedValue.isEmpty)
                        .accessibilityIdentifier("live-settings.default.\(field.key)")
                }
            }
            if !field.help.isEmpty {
                Text(field.help).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func guidanceSection(_ settings: LiveSettings) -> some View {
        Section {
            TextEditor(text: $guidance)
                .frame(minHeight: 140)
                .font(.callout)
                .accessibilityIdentifier("live-settings.guidance")
            HStack {
                Text("\(guidance.count) / \(settings.guidanceMaxLength)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(guidance.count > settings.guidanceMaxLength ? Color.red : Color.secondary)
                    .accessibilityIdentifier("live-settings.guidance.count")
                Spacer()
                Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = guidance }
                    .buttonStyle(.borderless)
                    .disabled(guidance.isEmpty)
                    .accessibilityIdentifier("live-settings.guidance.copy")
            }
        } header: {
            Text("Live mode guidance")
        } footer: {
            Text("Appended to the live model's instructions on every turn, typed and spoken; where it conflicts with the root's AGENTS.md, the guidance wins. The live agent can edit it too, and the history shows when it did.")
        }
    }

    @ViewBuilder
    private func historySection(_ settings: LiveSettings) -> some View {
        if !settings.history.isEmpty {
            Section("History") {
                ForEach(settings.history) { change in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Label(change.byAgent ? "Agent" : "Person", systemImage: change.byAgent ? "cpu" : "person.fill")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background((change.byAgent ? Color.orange : Color.indigo).opacity(0.15), in: Capsule())
                            Text(change.actor).font(.caption).lineLimit(1)
                            Spacer()
                            if let createdAt = change.createdAt {
                                Text(createdAt.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        ForEach(change.keys, id: \.self) { key in
                            Text(describe(key, change.changes[key], settings)).font(.caption).foregroundStyle(.secondary)
                        }
                        if change.touchesGuidance {
                            Button("Restore guidance from before this edit") { Task { await restore(change) } }
                                .buttonStyle(.borderless)
                                .font(.caption)
                                .disabled(saving)
                                .accessibilityIdentifier("live-settings.restore.\(change.id)")
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    // MARK: - Values

    /// A field's saved value as its editor shows it: "" when it is at its default.
    private func saved(_ field: LiveSettingField, in settings: LiveSettings) -> String {
        settings.isOverridden(field.key) ? settings.value(field.key).liveSettingText : ""
    }

    private func binding(_ field: LiveSettingField, _ settings: LiveSettings) -> Binding<String> {
        Binding(
            get: { edits[field.key] ?? saved(field, in: settings) },
            set: { edits[field.key] = $0 }
        )
    }

    private func defaultText(_ field: LiveSettingField) -> String {
        let text = field.defaultValue?.liveSettingText ?? ""
        return text.isEmpty ? "not set" : text
    }

    private func rangeText(_ field: LiveSettingField) -> String? {
        guard let low = field.min, let high = field.max else { return nil }
        return "\(JSONValue.number(low).liveSettingText)–\(JSONValue.number(high).liveSettingText)"
    }

    /// "Speaking speed: 1 → 0.8"; the guidance by name only.
    private func describe(_ key: String, _ diff: LiveSettingChange.Diff?, _ settings: LiveSettings) -> String {
        guard key != "guidance" else { return "Live mode guidance edited" }
        let label = settings.fields.first { $0.key == key }?.label ?? key
        let before = diff?.before?.liveSettingText ?? ""
        let after = diff?.after?.liveSettingText ?? ""
        return "\(label): \(before.isEmpty ? "not set" : before) → \(after.isEmpty ? "not set" : after)"
    }

    /// The edits that differ from what is saved: the `PATCH` body. Only these are sent.
    private var pendingChanges: [String: JSONValue] {
        guard let settings else { return [:] }
        var changes: [String: JSONValue] = [:]
        for field in settings.fields {
            guard let edited = edits[field.key] else { continue }
            var text = edited.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text != saved(field, in: settings) else { continue }
            if field.type != .choice {
                text = text.replacingOccurrences(of: ",", with: ".")
                if let number = Double(text) {
                    changes[field.key] = .number(number)
                    continue
                }
            }
            changes[field.key] = .string(text)
        }
        let trimmed = guidance.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != settings.guidance { changes["guidance"] = .string(trimmed) }
        return changes
    }

    // MARK: - Loading and writing

    private func load() async {
        do {
            show(try await api.liveSettings())
            error = nil
        } catch {
            self.error = (error as? ZimmerError)?.userMessage ?? "Couldn't reach Zimmer."
        }
    }

    private func show(_ fresh: LiveSettings) {
        settings = fresh
        edits = [:]
        guidance = fresh.guidance
    }

    private func save() async {
        let changes = pendingChanges
        guard !changes.isEmpty else { return }
        await write { try await api.updateLiveSettings(changes) }
    }

    private func reset() async {
        await write { try await api.resetLiveSettings() }
    }

    private func restore(_ change: LiveSettingChange) async {
        await write { try await api.restoreLiveGuidance(changeID: change.id) }
    }

    /// One write. The screen then shows what is saved, and an open voice call is sent the
    /// `session.update` that brings it up to the new settings.
    private func write(_ request: () async throws -> LiveSettings) async {
        saving = true
        defer { saving = false }
        do {
            let fresh = try await request()
            show(fresh)
            error = nil
            notice = fresh.summary
            if fresh.changed ?? true {
                LiveWarmKeeper.shared.settingsChanged()
                await LiveCall.shared.refreshSession()
            }
        } catch {
            self.error = (error as? ZimmerError)?.userMessage ?? "Couldn't save the Live settings."
        }
    }
}
