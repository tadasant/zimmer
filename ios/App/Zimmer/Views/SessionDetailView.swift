import SwiftUI
import ZimmerKit

/// One session's state, for the detail screen. Holds no rules of its own: what can be
/// followed up or archived is `SessionDetail`'s, what happens is the server's.
@MainActor
final class SessionDetailModel: ObservableObject {
    /// The session's id — or, below zero, the placeholder a page opened on while the server
    /// was still being asked to start the session (`AppModel.startSession`), until `adopt`.
    @Published private(set) var id: Int
    let api: ZimmerAPI
    /// Hands an error the whole app cares about (a sign-in that ended) to `AppModel`.
    var report: (ZimmerError) -> Void = { _ in }

    @Published private(set) var detail: SessionDetail? { didSet { noteChange() } }
    /// The newest window and the pages read back past the server's one-read cap.
    @Published private(set) var pages = ConversationPages() { didSet { noteChange() } }
    /// The newest window, as last read.
    var conversation: Conversation? { pages.newest }
    /// How far back the conversation reads: a hundred at first, a hundred more on *Show
    /// earlier*, up to what the server returns in one read.
    @Published private(set) var conversationLimit = Conversation.pageSize
    /// *Show earlier* is reading: a second tap waits for it, and polls stand aside.
    @Published private(set) var isLoadingEarlier = false
    /// The session has been opened once, as a person opening it (`viewed=true`); later
    /// reads are the page keeping current and record nothing.
    private var opened = false
    /// Called once the open has marked the session's notifications read, for the badge.
    var onOpened: () -> Void = {}
    @Published private(set) var isLoading = false
    /// Messages sent from here that the server has not yet shown back, drawn after the
    /// conversation from the moment each is sent.
    @Published private(set) var outgoing = OutgoingMessages()
    /// The photos and files each outgoing message went with, until the server took it: what
    /// *Try again* sends again and *Edit* puts back on the composer.
    private var outgoingAttachments: [UUID: [MessageAttachment]] = [:]
    /// Actions shown at the tap whose answer is still out: a poll landing meanwhile would put
    /// the server's older state over them, so polls stand aside until they are answered.
    var actionsInFlight = 0
    @Published var error: ZimmerError?
    @Published var notice: String?
    /// What is typed and not yet sent, kept per session across leaving and relaunching.
    @Published var draft: String {
        didSet { drafts.save(draft, for: id) }
    }
    /// The deployment's own drafts (`AppModel.drafts`): the same session id on another
    /// deployment is another session, and its draft is not this one's.
    private let drafts: DraftStore
    /// The messages waiting for the turn in flight to end (`QueueCard`).
    @Published var queue: [QueuedMessage] = [] { didSet { noteChange() } }
    /// Messages accepted and never delivered (`UndeliveredCard`): read-only, as the web shows them.
    @Published private(set) var undelivered: [QueuedMessage] = [] { didSet { noteChange() } }
    /// Bumped by every change to what is shown that does not come from a poll, so a poll that
    /// read before an edit landed throws its stale answer away rather than undoing the edit.
    private var revision = 0
    private var applyingPoll = false
    /// The queue's manager is open: a poll then would move rows under a finger.
    var pollPaused = false
    /// Photos and files going with the next message.
    @Published var attachments: [MessageAttachment] = []
    /// What MCP servers have asked and are waiting on (`PromptCard`).
    @Published var prompts: [PendingElicitation] = []
    /// The catalog (`GET /api/v1/configs`), read once: what names the session's goal and
    /// what the goal picker offers. Nil until it reads, and the page works without it.
    @Published private(set) var configs: AppConfigs?
    /// The skills catalog (`GET /api/v1/skills`), read once: what the composer's "/" offers,
    /// narrowed to this session's own. Nil until it reads, and the composer works without it.
    @Published private(set) var skills: [CatalogItem]?
    private var loadingConfigs = false
    /// What the session has spent, in dollars at list price (`GET /api/v1/costs?session_id=`,
    /// over its whole life): the web header's muted figure beside the id. Read beside the page
    /// on each load, not on polls; nil until it reads, and zero draws nothing, as on the web.
    @Published private(set) var cost: Double?

    init(id: Int, api: ZimmerAPI, drafts: DraftStore) {
        self.id = id
        self.api = api
        self.drafts = drafts
        self.draft = drafts.draft(for: id)
    }

    /// The page opened on a placeholder: nothing to read until the server has answered with
    /// the session's id.
    var isPlaceholder: Bool { id < 0 }

    /// The server answered the start this page opened on: the page is session `realID`'s from
    /// here, read at once. The draft is the real session's own.
    func adopt(_ realID: Int) async {
        guard isPlaceholder else { return }
        id = realID
        draft = drafts.draft(for: realID)
        await load()
    }

    func load() async {
        guard !isPlaceholder else { return }
        // Beside the page's own reads, not before them: the catalog only names the goal and
        // fills the composer's "/".
        if configs == nil || skills == nil, !loadingConfigs {
            loadingConfigs = true
            Task { await loadConfigs() }
        }
        isLoading = true
        defer { isLoading = false }
        do {
            if opened {
                detail = try await api.session(id)
            } else {
                detail = try await api.openSession(id)
                opened = true
                onOpened()
            }
            pages.receive(try await api.conversation(id, limit: conversationLimit))
            // The queue is a panel, not the page: one that will not load keeps what it last
            // showed rather than failing the session — unless the sign-in has ended.
            do {
                queue = try await api.queue(id)
                undelivered = try await api.undeliveredMessages(id)
            } catch ZimmerError.unauthorized {
                report(.unauthorized)
            } catch {}
            do {
                prompts = try await api.pendingElicitations(id)
            } catch ZimmerError.unauthorized {
                report(.unauthorized)
            } catch {}
            error = nil
            // Beside the page, not before it: the figure is a secondary signal.
            Task { await loadCost() }
        } catch {
            fail(error)
        }
    }

    /// A ledger that will not read leaves the figure as it was; the next load tries again.
    private func loadCost() async {
        guard let session = detail?.session else { return }
        if let spent = try? await api.sessionCost(session.id, createdAt: session.createdAt) { cost = spent }
    }

    /// The catalog and the skills, once each. One that will not read leaves the goal's words,
    /// or "/" offering nothing, and the next load tries again.
    private func loadConfigs() async {
        defer { loadingConfigs = false }
        if configs == nil {
            do {
                configs = try await api.configs()
            } catch ZimmerError.unauthorized {
                report(.unauthorized)
            } catch {}
        }
        if skills == nil {
            do {
                skills = try await api.catalog(.skills)
            } catch ZimmerError.unauthorized {
                report(.unauthorized)
            } catch {}
        }
    }

    /// Read everything again without showing it: the web UI's page updates as the session
    /// moves, and this is that, by asking. A failed read leaves what is on screen, except a
    /// sign-in that ended.
    func poll() async {
        guard !isPlaceholder, !isLoading, actionsInFlight == 0, !isLoadingEarlier, !pollPaused, detail?.session.status != .archived else { return }
        let started = revision
        let limit = conversationLimit
        do {
            let latest = try await api.session(id)
            // The last few messages, joined to what is on screen; the whole window again only
            // when they cannot be, so a running session is not read in full every few seconds.
            var read = pages
            if !read.receiveTail(try await api.conversation(id, limit: ConversationPages.tailSize)) {
                read.receive(try await api.conversation(id, limit: limit))
            }
            let wantsQueue = latest.session.status == .running || latest.session.status == .waiting || !queue.isEmpty
            let queued = wantsQueue ? try? await api.queue(id) : []
            // A message that left the queue was delivered or retired as stale; only then is
            // there anything new to read about what was never delivered.
            let retired: [QueuedMessage]? = queued != nil && queued != queue ? try? await api.undeliveredMessages(id) : nil
            // An edit, a send or *Show earlier* landed while this was reading, or an action is
            // out whose answer the page is showing ahead of: its answer wins.
            guard started == revision, limit == conversationLimit, !pollPaused, actionsInFlight == 0 else { return }
            applyingPoll = true
            defer { applyingPoll = false }
            if latest != detail { detail = latest }
            if read != pages { pages = read }
            if let queued, queued != queue { queue = queued }
            if let retired, retired != undelivered { undelivered = retired }
            // The error on screen is an action's (a poll's own failures are never shown), so
            // a quiet read leaves it for the person to read.
        } catch ZimmerError.unauthorized {
            report(.unauthorized)
        } catch {}
    }

    private func noteChange() {
        if !applyingPoll { revision += 1 }
        // What the server now shows itself comes off the page's own list of what it sent.
        outgoing.reconcile(conversation: shownConversation, queue: queue)
    }

    /// How often to read again: often while a turn is running or about to, rarely otherwise.
    var pollInterval: Duration {
        switch detail?.session.status {
        case .running, .waiting: return .seconds(5)
        default: return .seconds(20)
        }
    }

    /// Widen the window by a page and read again: the web UI's transcript reading back as
    /// you scroll up.
    func showEarlier() async {
        guard !isLoadingEarlier else { return }
        isLoadingEarlier = true
        defer { isLoadingEarlier = false }
        if conversationLimit < Conversation.maxLimit {
            let next = min(conversationLimit + Conversation.pageSize, Conversation.maxLimit)
            do {
                pages.receive(try await api.conversation(id, limit: next))
                // Only once the wider read is on screen: a read that failed leaves the button.
                conversationLimit = next
                error = nil
            } catch {
                fail(error)
            }
            return
        }
        // Past the cap, a page at a time from the oldest message on screen, as the web UI's
        // transcript reads back as you scroll up.
        guard let shown = shownConversation, shown.firstPosition > 0 else { return }
        do {
            let page = try await api.earlierMessages(id, before: shown.firstPosition, limit: Conversation.pageSize)
            pages.prepend(page, before: shown.firstPosition)
            error = nil
        } catch {
            fail(error)
        }
    }

    /// What the page shows: the pages read back, then the newest window.
    var shownConversation: Conversation? { pages.shown }

    func fail(_ error: Error) {
        let zimmerError = error as? ZimmerError ?? .transport(error)
        self.error = zimmerError
        report(zimmerError)
        Haptics.failure()
    }

    /// Send the draft: delivered now, or queued behind a turn in flight. `now` ends that
    /// turn instead — the web UI's "Send Now". The composer empties and the message shows under
    /// the conversation at the tap; the server is asked after. One it refuses stays there as
    /// *Not sent*, with the words kept for *Try again* or *Edit*.
    /// `separate` gives a queued message a turn of its own, instead of joining the one waiting.
    func send(now: Bool = false, separate: Bool = false) async {
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        let sending = attachments
        draft = ""
        // Only what went: anything added while it was sending stays for the next message.
        attachments.removeAll { attached in sending.contains { $0.id == attached.id } }
        let message = OutgoingMessage(content: prompt, attachmentCount: sending.count, now: now, separate: separate, conversationTotal: shownConversation?.total ?? 0)
        outgoing.add(message)
        if !sending.isEmpty { outgoingAttachments[message.id] = sending }
        error = nil
        Haptics.success()
        await deliver(message, attachments: sending)
    }

    /// A message that was not sent, sent again — with the photos and files that went with it.
    func retrySend(_ id: UUID) async {
        guard var message = outgoing.take(id) else { return }
        message.state = .sending
        message.sentAt = Date()
        message.conversationTotal = shownConversation?.total ?? 0
        outgoing.add(message)
        await deliver(message, attachments: outgoingAttachments[id] ?? [])
    }

    /// A message that was not sent, back in the composer to be changed, its photos and files
    /// back on the composer with it.
    func editFailedSend(_ id: UUID) {
        guard let message = outgoing.take(id) else { return }
        draft = draft.isEmpty ? message.content : draft + "\n" + message.content
        for attachment in outgoingAttachments.removeValue(forKey: id) ?? [] where !attachments.contains(where: { $0.id == attachment.id }) {
            attachments.append(attachment)
        }
    }

    private func deliver(_ message: OutgoingMessage, attachments sending: [MessageAttachment]) async {
        do {
            let result: FollowUpResult
            if message.separate {
                result = try await api.followUpSeparately(id, prompt: message.content, attachments: sending)
            } else if !sending.isEmpty {
                result = try await api.followUp(id, prompt: message.content, attachments: sending, now: message.now)
            } else if message.now {
                result = try await api.sendNow(id, prompt: message.content)
            } else {
                result = try await api.followUp(id, prompt: message.content)
            }
            outgoing.delivered(message.id, queued: result.queued)
            outgoingAttachments[message.id] = nil
            notice = result.queued ? "Queued — it goes in when the current turn ends." : (message.now ? "Sent now." : "Sent.")
            // The transcript and the queue as they now stand are what take the bubble down — a
            // poll that read while the send was out may already have the message.
            outgoing.reconcile(conversation: shownConversation, queue: queue)
            await poll()
        } catch {
            let zimmerError = error as? ZimmerError ?? .transport(error)
            outgoing.failed(message.id, zimmerError.userMessage)
            report(zimmerError)
            Haptics.failure()
        }
    }

    /// Add what the pickers returned, refusing anything the server would refuse — the whole
    /// message would fail on it — and saying what could not be read at all.
    func attach(_ new: [MessageAttachment], problems: [String] = []) {
        if let refused = attachments.attach(new, problems: problems) {
            notice = refused
            Haptics.failure()
        }
    }

    /// One action from the session's menu. With `optimistic`, the page shows the session as
    /// the action is expected to leave it at the tap — `optimistic` writes that onto a copy —
    /// and the server's answer replaces it; a refusal puts the session back as it was, with the
    /// refusal over the page. Without `optimistic`, the toast shows at the tap and the page
    /// changes on the answer.
    @discardableResult
    func apply(_ done: String, optimistic: ((inout SessionSummary) -> Void)? = nil, _ action: (ZimmerAPI) async throws -> SessionSummary) async -> Bool {
        let before = detail?.session
        if let optimistic, var guess = before {
            optimistic(&guess)
            detail?.session = guess
        }
        notice = done
        error = nil
        Haptics.success()
        actionsInFlight += 1
        defer { actionsInFlight -= 1 }
        do {
            let session = try await action(api)
            detail?.session = session
            return true
        } catch {
            if optimistic != nil, let before { detail?.session = before }
            if notice == done { notice = nil }
            fail(error)
            return false
        }
    }

    /// Mark the CarPlay fit by hand, or clear it. A standing mark that outranks this one is
    /// kept, and the notice says why rather than claiming it changed.
    func setCarplayFit(_ change: CarplayFitChange) async {
        actionsInFlight += 1
        defer { actionsInFlight -= 1 }
        do {
            let result = try await api.setCarplayFit(id, change)
            detail?.session = result.session
            notice = result.applied ? change.done : (result.message ?? "The CarPlay fit was kept as it was.")
            error = nil
            if result.applied { Haptics.success() } else { Haptics.failure() }
        } catch {
            fail(error)
        }
    }

    /// Promote or demote: the class changes at the tap. A promotion that tried to start the
    /// session and could not says why once the server has answered, rather than claiming it
    /// worked.
    func reschedule(priority: Bool) async {
        let done = priority ? "Promoted to priority." : "Demoted to spot, top of the queue."
        var change: SchedulingChange?
        let applied = await apply(done, optimistic: { $0.expectPriority(priority) }) { api in
            let answer = try await api.setSchedulingClass(self.id, priority: priority)
            change = answer
            return answer.session
        }
        guard applied, let change else { return }
        notice = change.startMessage.map { "\(done) \($0)" } ?? done
        if change.startOutcome == "refused" { Haptics.failure() }
        // Why it was waiting has changed with it: the banners are read again.
        await load()
    }

    /// The web page's class select, in its words: *Derive it* lets the genesis decide again.
    /// Like a promotion, a change that makes a waiting session priority starts it, and one
    /// that could not says why.
    func setSchedulingClass(_ choice: SchedulingClassChoice) async {
        actionsInFlight += 1
        defer { actionsInFlight -= 1 }
        do {
            let change = try await api.setSchedulingClass(id, to: choice)
            detail?.session = change.session
            let done = "This session is now \(change.session.priorityClass ?? "derived")."
            notice = change.startMessage.map { "\(done) \($0)" } ?? done
            error = nil
            if change.startOutcome == "refused" { Haptics.failure() } else { Haptics.success() }
            await load()
        } catch {
            fail(error)
        }
    }

    /// What the composer's "/" offers this session: its own skills a person may invoke.
    var slashCommands: [SlashCommand] {
        guard let session = detail?.session, let skills else { return [] }
        return SlashCommand.available(in: skills, for: session)
    }

    /// The web UI's "Copy full transcript": the whole transcript as text, on the pasteboard.
    func copyTranscript() async {
        do {
            UIPasteboard.general.string = try await api.transcriptText(id)
            notice = "Transcript copied"
            error = nil
            Haptics.success()
        } catch {
            fail(error)
        }
    }

    /// Answer a prompt. Its card goes at the tap and the server is asked after; a refusal (a
    /// relay-only sign-in) brings the card back with the refusal over the page, and a prompt
    /// answered elsewhere or expired stays gone, the page read again to say so.
    func answer(_ prompt: PendingElicitation, _ answer: ElicitationAnswer, content: String?) async {
        prompts.removeAll { $0.id == prompt.id }
        switch answer {
        case .accept: notice = "Accepted"
        case .decline: notice = "Declined"
        case .cancel: notice = "Dismissed — the MCP server was told nobody decided."
        }
        error = nil
        Haptics.success()
        actionsInFlight += 1
        defer { actionsInFlight -= 1 }
        do {
            try await api.answerElicitation(prompt.id, answer: answer, content: content)
            await load()
        } catch let failure as ZimmerError {
            notice = nil
            switch failure {
            case .unauthorized:
                report(failure)
            case .http(status: 403, _):
                if !prompts.contains(where: { $0.id == prompt.id }) { prompts.append(prompt) }
                self.error = failure
            // Answered elsewhere, or expired: the card stays gone, and the page says where
            // things stand now — the refusal after the read, which would clear it.
            default:
                await load()
                self.error = failure
            }
            Haptics.failure()
        } catch {
            notice = nil
            if !prompts.contains(where: { $0.id == prompt.id }) { prompts.append(prompt) }
            self.error = .transport(error)
            Haptics.failure()
        }
    }

    /// An action the server answers with a sentence rather than the session.
    func run(_ action: (ZimmerAPI) async throws -> String) async {
        do {
            notice = try await action(api)
            error = nil
            Haptics.success()
            await load()
        } catch {
            fail(error)
        }
    }
}

struct SessionDetailView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @StateObject private var model: SessionDetailModel
    @State private var choosingModel = false
    @State private var editingCatalog: CatalogKind?
    /// MCP servers a save chose that need the browser's OAuth flow before they connect.
    @State private var authorizing: [String]?
    @State private var pendingAuthorizing: [String]?
    /// The web UI's log-level filter, as far as the conversation goes. Minimal by default:
    /// on a phone the tool traffic buries the words.
    @State private var level: ConversationLevel = .minimal
    @State private var confirmingMerge = false
    @State private var editing: EditedText?
    @State private var renaming = false
    /// The web page's precedence field, in an alert as the rename is.
    @State private var editingPrecedence = false
    @State private var newPrecedence = ""
    @State private var showingLogs = false
    @State private var showingSubagents = false
    @State private var newTitle = ""
    @State private var answering: PendingElicitation?
    @State private var forking: ConversationMessage?
    /// The queued-turn banner's Force, waiting on its confirmation: the turn it would stop,
    /// and the server's words for what that costs.
    @State private var forcing: (victim: Int, confirm: String)?
    /// A banner's action is in flight.
    @State private var acting = false
    /// The snooze menu's *Custom…*, open in its sheet.
    @State private var customSnoozing = false
    /// A restart that takes this session over, waiting on its confirmation: the web UI's words
    /// for what it will do.
    @State private var confirmingRestart: String?
    @Environment(\.scenePhase) private var scenePhase
    /// Where the end of the conversation sits in the scroll view, and how tall the view is:
    /// new messages are followed only while the end is in view, so reading back is never
    /// yanked to the bottom. Read from geometry — in a stack that is not lazy, `onAppear` fires
    /// when a view is added, not when it scrolls into sight.
    @State private var endY: CGFloat = 0
    @State private var viewportHeight: CGFloat = 0
    private var atEnd: Bool { endY <= viewportHeight + 80 }
    /// The conversation has been read once: what follows is new messages arriving.
    @State private var conversationArrived = false
    /// The reader went to the transcript (its chip, *Newest message*, back from full screen):
    /// new messages are followed from then on while the end is in view. A page sitting on its
    /// summary is not pulled down to a new message, however short the conversation.
    @State private var readingTranscript = false
    /// `-ZimmerFixtureOpenPanels`: the page opens at the details card with its folded rows
    /// open, so `ios/bin/ui-test` can photograph them.
    @State private var fixtureOpensPanels = false
    /// `-ZimmerFixtureSection` and `-ZimmerFixtureFullScreen`: the page opens jumped to a
    /// section, or with its transcript full screen, so `ios/bin/ui-test` can photograph them.
    @State private var fixtureSection: SessionPageSection?
    @State private var fixtureFullScreen = false
    /// The strip's sections whose top has scrolled up to it; the one being read is the last.
    @State private var reachedSections: Set<SessionPageSection> = []
    /// The section a chip just jumped to: lit until the reader scrolls on from it.
    @State private var jumpedTo: SessionPageSection?
    /// The jump is still scrolling: the sections it passes do not take the light from it.
    @State private var jumping = false
    /// Counts the jumps, so only the latest one's end clears `jumping`.
    @State private var jumps = 0
    /// Where the strip ends, in global coordinates: the top of what the page shows.
    @State private var stripBottom: CGFloat = 0
    /// The top of what the scroll view shows, under the navigation bar, in global coordinates:
    /// the edge when the page has no strip.
    @State private var scrollTop: CGFloat = 0
    /// The bottom of the header's agent root chip, in global coordinates; nil until it is first
    /// drawn (a session with no root draws none, and the title then has nothing to carry). Once it has scrolled up out of sight the title carries the root instead.
    @State private var rootChipBottom: CGFloat?
    /// Bumped to open the hierarchy's or the human messages' folded row as a chip jumps to it.
    @State private var opensHierarchy = 0
    @State private var opensHumanMessages = 0
    /// The transcript is full screen. Never kept: the page always opens without it.
    @State private var readingFullScreen = false
    /// The message reached on the page, and in the full-screen transcript.
    @State private var pageReading = ReadingPosition()
    @State private var fullScreenReading = ReadingPosition()

    /// Short answers a person gives most often — on a phone, typing is the expensive part.
    static let quickReplies = ["Yes, go ahead.", "Merge it.", "Not yet — hold off."]

    /// The two long texts a session carries, each edited in a sheet.
    enum EditedText: String, Identifiable {
        case notes, goal
        var id: String { rawValue }
    }

    /// The id this page was pushed with: the session's, or the placeholder a start opened on
    /// (`AppModel.startSession`), which stays in the navigation path after the model has
    /// adopted the session's own id. What "this page is the one in front" compares against.
    private let openedAs: Int

    init(id: Int, api: ZimmerAPI, drafts: DraftStore) {
        openedAs = id
        _model = StateObject(wrappedValue: SessionDetailModel(id: id, api: api, drafts: drafts))
    }

    private var isFront: Bool { app.path.last == openedAs && app.tab == .sessions }

    var body: some View {
        ScrollViewReader { proxy in
            page(proxy)
                .onChange(of: model.conversation?.messages.last?.id) { _, _ in
                    guard model.conversation != nil else { return }
                    // The page opens at its top, on the status summary: where things stand is
                    // what a person opening a session wants first. The transcript is a chip
                    // away, at its newest message. Afterwards new messages are followed only
                    // while the end is in view.
                    if !conversationArrived {
                        conversationArrived = true
                        let panels = fixtureOpensPanels
                        let section = fixtureSection
                        // After the layout that adds the messages, or the scroll can miss.
                        Task { @MainActor in
                            if panels { proxy.scrollTo(Self.panelsAnchor, anchor: .top) }
                            if let section { jump(to: section, proxy) }
                            if fixtureFullScreen { openFullScreen() }
                        }
                    } else if atEnd, readingTranscript || reachedSections.contains(.transcript) {
                        withAnimation { proxy.scrollTo(Self.endAnchor, anchor: .bottom) }
                    }
                }
                .onChange(of: readingFullScreen) { _, fullScreen in
                    guard !fullScreen else { return }
                    // Back at the message reached full screen, or at the newest.
                    let target = fullScreenReading.target(in: shownMessages)
                    readingTranscript = true
                    Task { @MainActor in
                        if let target {
                            proxy.scrollTo(ReadingPosition.anchor(target), anchor: .top)
                        } else {
                            await settleAtEnd(proxy, anchor: Self.endAnchor, animated: false, endY: { endY }, reached: { atEnd })
                        }
                    }
                }
        }
        // The web UI's page streams as the session moves; this reads again while it is on
        // screen, and at once when the app comes back to the front.
        .task(id: model.pollInterval) {
            while !Task.isCancelled {
                try? await Task.sleep(for: model.pollInterval)
                guard !Task.isCancelled else { return }
                // Only while this session is the screen in front, whatever SwiftUI keeps alive.
                guard isFront else { continue }
                // The full-screen transcript reads for itself while it covers the page.
                guard !readingFullScreen else { continue }
                await model.poll()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.poll() } }
        }
        .sheet(isPresented: $customSnoozing) {
            CustomSnoozeSheet { until in
                let label = until.formatted(date: .abbreviated, time: .shortened)
                let id = model.id
                Task { await model.apply("Snoozed until \(label)", optimistic: { $0.expect(.snoozed(until: until)) }) { try await $0.setVisibility(id, .snoozed(until: until)) } }
            }
        }
        .confirmationDialog(
            "Restart this session?",
            isPresented: Binding(get: { confirmingRestart != nil }, set: { if !$0 { confirmingRestart = nil } }),
            titleVisibility: .visible
        ) {
            Button("Restart") {
                let id = model.id
                Task { await model.apply("Restarted", optimistic: { $0.expectRestarted() }) { try await $0.restart(id) } }
            }
        } message: {
            // The web page's own confirm text for this session's restart.
            Text(confirmingRestart ?? "")
        }
        .sheet(item: $answering) { prompt in
            ElicitationSheet(prompt: prompt) { answer, content in
                Task { await model.answer(prompt, answer, content: content) }
            }
        }
        .confirmationDialog("Fork from this message?", isPresented: Binding(get: { forking != nil }, set: { if !$0 { forking = nil } }), titleVisibility: .visible, presenting: forking) { message in
            Button("Fork") {
                // The fork's page opens at once, on the message it forks from; the session
                // fills it in when the server has made it.
                if let index = message.transcriptIndex {
                    let id = model.id
                    app.startSession(prompt: nil, title: "Fork of #\(id)", editable: false) { try await $0.fork(id, at: index).id }
                }
            }
            .accessibilityIdentifier("fork.confirm")
        } message: { _ in
            Text("A new session starts from the conversation up to here, waiting for your next message. This one is unchanged.")
        }
    }

    static let endAnchor = "conversation.end"
    static let panelsAnchor = "detail.panels.anchor"

    private func page(_ proxy: ScrollViewProxy) -> some View {
        // Four expressions, not one: a single chain this long exceeds the Release build's
        // type-check budget (#1284's TestFlight build), where the Debug build's is larger.
        chrome(sheets(dialogs(scrollPage(proxy))))
    }

    private func scrollPage(_ proxy: ScrollViewProxy) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if model.isPlaceholder, let start = app.pendingStarts[openedAs] {
                    PendingStartHeader(start: start, retry: { app.retryStart(openedAs) }, edit: start.editable ? { app.editStart(openedAs) } : nil)
                }
                if let detail = model.detail {
                    header(detail)
                        .pageSection(.overview, edge: stripBottom, reached: $reachedSections)
                    // Why it is waiting and what to do about it: under the header, as the web
                    // page's header stacks them, above everything else.
                    WaitingBanners(banners: detail.waiting.banners, busy: acting) { perform($0) }
                    summaryCard(detail, proxy)
                    if detail.session.status == .failed, let failure = detail.session.metadata, failure.hasFailureDetails {
                        FailureCard(failure: failure)
                    }
                    // Goal check, goal, notes, MCP servers, hierarchy and human messages share one
                    // card, divided rather than stacked, as the web UI's panel group is.
                    DetailsCard(
                        detail: detail,
                        goal: model.configs?.goal(matching: detail.session.goal),
                        catalogRead: model.configs != nil,
                        expanded: fixtureOpensPanels,
                        opensHierarchy: opensHierarchy,
                        opensHumanMessages: opensHumanMessages,
                        sectionEdge: stripBottom,
                        reachedSections: $reachedSections,
                        edit: { editing = $0 },
                        rootDefaults: { $0.rootDefaults(for: detail.session, in: model.configs) },
                        editCatalog: { editingCatalog = $0 }
                    ) { junior, uncle in
                        Task { await model.detachUncle(junior, uncle: uncle) }
                    }
                    .id(Self.panelsAnchor)
                } else if model.isLoading {
                    LoadingState(text: "Loading session…").padding(.top, 60)
                }
                if let error = model.error { ErrorBanner(error: error) }
                // At the top, as the web UI's approval banner is: the session is stopped on it.
                ForEach(model.prompts) { prompt in
                    PromptCard(prompt: prompt) { answering = prompt }
                }
                if let conversation = model.shownConversation {
                    conversationSection(conversation, edge: stripBottom, reading: pageReading)
                        .pageSection(.transcript, edge: stripBottom, reached: $reachedSections)
                }
                // What was sent from here and the server has not shown back yet, after the
                // conversation, as the web composer's bubble shows a message before the
                // transcript has it. The words a start opened on are the first of them.
                if model.isPlaceholder, let start = app.pendingStarts[openedAs], let prompt = start.prompt {
                    OutgoingBubble(message: OutgoingMessage(content: prompt, state: start.state.isFailed ? .failed("") : .sending, conversationTotal: 0), retry: nil, edit: nil)
                }
                ForEach(model.outgoing.messages) { message in
                    OutgoingBubble(message: message, retry: { Task { await model.retrySend(message.id) } }, edit: { model.editFailedSend(message.id) })
                        .id("outgoing.\(message.id)")
                }
                // Under the conversation and above the composer, where the web UI puts them.
                if !model.undelivered.isEmpty {
                    UndeliveredCard(messages: model.undelivered)
                }
                if !model.queue.isEmpty {
                    QueueCard(model: model)
                }
                Color.clear
                    .frame(height: 1)
                    .id(Self.endAnchor)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .scrollView).minY } action: { y in
                        endY = y
                        pageReading.atEnd = y <= viewportHeight + 80
                    }
            }
            .padding(.horizontal, Theme.margin)
            .padding(.vertical, 12)
            .animation(.snappy(duration: 0.3), value: model.detail == nil)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
        .readsTopEdge($scrollTop)
        // Pinned under the navigation bar, however long the transcript: every section a tap away.
        .safeAreaInset(edge: .top, spacing: 0) {
            if let detail = model.detail {
                let sections = SessionPageSection.available(in: detail, hasConversation: model.shownConversation != nil)
                // A lone chip with nothing to read full screen is no navigation at all.
                if sections.count > 1 {
                    SectionStrip(
                        sections: sections,
                        current: jumpedTo ?? SessionPageSection.current(reached: reachedSections, in: sections),
                        jump: { jump(to: $0, proxy) },
                        fullScreen: model.shownConversation == nil ? nil : { openFullScreen() }
                    )
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { stripBottom = $0 }
                }
            }
        }
        .onChange(of: reachedSections) { _, _ in
            // Scrolling on from a jump hands the light back to what is being read.
            if !jumping { jumpedTo = nil }
        }
        .background(Theme.ground)
        .navigationTitle(model.isPlaceholder ? Text("Starting…") : Text(verbatim: "#\(model.id)"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent }
        // The start this page opened on was answered: the page is that session's from here.
        .onChange(of: app.pendingStarts[openedAs]?.state, initial: true) { _, state in
            guard case let .started(id)? = state else { return }
            app.forgetStart(openedAs)
            Task { await model.adopt(id) }
        }
        // A page remade on its placeholder after the start was forgotten (the view torn down and
        // back) takes the session the placeholder became.
        .task {
            if model.isPlaceholder, let id = app.startedSessions[openedAs] { await model.adopt(id) }
        }
    }

    /// What the page opens on. A session without a summary yet says so, with the transcript a
    /// tap away, rather than opening on the details card.
    private func summaryCard(_ detail: SessionDetail, _ proxy: ScrollViewProxy) -> some View {
        let id = model.id
        let readTranscript: (() -> Void)? = model.shownConversation == nil ? nil : { jump(to: .transcript, proxy) }
        return SummaryCard(status: detail.statusSummary, sessionStatus: detail.session.status, conversationIsEmpty: model.shownConversation?.messages.isEmpty == true, readTranscript: readTranscript) {
            Task { await model.run { try await $0.regenerateStatusSummary(id) } }
        }
    }

    // The two strings the dialogs interpolate, built here: an interpolation with `??` inside a
    // literal is the kind of expression the type checker spends longest on.
    private var mergeButtonTitle: String {
        "Merge \(model.detail?.session.mergeablePullRequest?.label ?? "PR")"
    }

    private var authorizingMessage: String {
        let names = authorizing ?? []
        return "\(names.joined(separator: ", ")) \(names.count == 1 ? "needs" : "need") OAuth, which happens in the browser: authorize from the session's page there. Its next turn waits until they are."
    }

    /// The page's dialogs and alerts.
    private func dialogs(_ content: some View) -> some View {
        content
            .confirmationDialog("Authorize the merge?", isPresented: $confirmingMerge, titleVisibility: .visible) {
                Button(mergeButtonTitle) {
                    Task { await model.run { try await $0.authorizeMerge(model.id).message } }
                }
            } message: {
                Text("The session is told to check for conflicts, merge, and archive itself. Your tap is the sign-off.")
            }
            .modifier(QueuedTrashQuestion { $0.id == model.id && isFront })
            // Trashed — here, or after *Trash anyway* — the page goes and the board offers Undo.
            .onChange(of: app.undoable?.id) { _, trashed in
                if trashed == model.id { dismiss() }
            }
            .confirmationDialog(
                "Force a worker thread?",
                isPresented: Binding(get: { forcing != nil }, set: { if !$0 { forcing = nil } }),
                titleVisibility: .visible
            ) {
                Button("Force", role: .destructive) {
                    if let victim = forcing?.victim {
                        let id = model.id
                        act { await model.run { try await $0.forceStart(id, expectedVictimID: victim).message } }
                    }
                }
                .accessibilityIdentifier("waiting.force.confirm")
            } message: {
                // The web page's own confirm text: whose turn stops, and what it loses.
                Text(forcing?.confirm ?? "")
            }
            .alert("Rename session", isPresented: $renaming) {
                TextField("Title", text: $newTitle)
                    .accessibilityIdentifier("rename.field")
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task { await model.apply("Renamed", optimistic: { $0.expectTitle(title) }) { try await $0.rename(model.id, title: title) } }
                }
                .disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .alert("Precedence", isPresented: $editingPrecedence) {
                TextField("Precedence", text: $newPrecedence)
                    .keyboardType(.numbersAndPunctuation)
                    .accessibilityIdentifier("precedence.field")
                Button("Cancel", role: .cancel) {}
                Button("Set") {
                    guard let value = Precedence.parse(newPrecedence) else { return }
                    let id = model.id
                    Task { await model.apply("Precedence is now \(value).", optimistic: { $0.expectPrecedence(value) }) { try await $0.setPrecedence(id, value) } }
                }
                .disabled(Precedence.parse(newPrecedence) == nil)
            } message: {
                // The web page's words beside the field: what the number does for this session.
                Text(model.detail?.session.precedenceHint ?? "")
            }
    }

    /// The page's sheets.
    private func sheets(_ content: some View) -> some View {
        content
            .sheet(isPresented: $choosingModel) { modelSheet }
            .sheet(item: $editingCatalog, onDismiss: {
                authorizing = pendingAuthorizing
                pendingAuthorizing = nil
            }) { kind in catalogSheet(kind) }
            .alert("Authorize in the browser", isPresented: Binding(get: { authorizing != nil }, set: { if !$0 { authorizing = nil } })) {
                if let url = app.webURL(for: model.id) {
                    Button("Open the session page") { openURL(url) }
                }
                Button("Later", role: .cancel) {}
            } message: {
                Text(verbatim: authorizingMessage)
            }
            .sheet(item: $editing) { field in
                switch field {
                case .notes:
                    TextEditSheet(title: "Edit Notes", placeholder: "Notes for this session", initial: model.detail?.session.notes ?? "") { text in
                        Task { await model.apply("Notes saved", optimistic: { $0.expectNotes(text) }) { try await $0.updateNotes(model.id, notes: text) } }
                    }
                case .goal:
                    // The web page's goal picker: the catalog's goals by name, or your own words.
                    GoalPickerSheet(goals: model.configs?.goals ?? [], current: model.detail?.session.goal) { text in
                        let name = model.configs?.goal(matching: text)?.title
                        let done: String = text.isEmpty ? "Goal cleared" : name.map { "Goal: \($0)" } ?? "Goal updated"
                        Task {
                            let saved = await model.apply(done, optimistic: { $0.expectGoal(text) }) { try await $0.updateGoal(model.id, goal: text) }
                            // The goal check rides on the session's page, not the PATCH's answer:
                            // read it again so it follows the goal.
                            if saved { await model.load() }
                        }
                    }
                }
            }
            .sheet(isPresented: $showingLogs) { SessionLogsView(id: model.id, api: model.api) }
            .sheet(isPresented: $showingSubagents) { SubagentsView(id: model.id, api: model.api) }
            .fullScreenCover(isPresented: $readingFullScreen) {
                FullScreenTranscript(model: model, position: fullScreenReading, isFront: { isFront }) { edge, reading in
                    if let conversation = model.shownConversation {
                        conversationSection(conversation, edge: edge, reading: reading)
                    }
                }
                .environmentObject(app)
            }
            // A link in it opened another of the app's screens, behind it: step aside.
            .onChange(of: app.linksOpened) { readingFullScreen = false }
    }

    /// What surrounds the page: the toast, the bubble, the composer, the reads and the fixture openers.
    private func chrome(_ content: some View) -> some View {
        content
            .overlay(alignment: .bottom) {
                // Above the composer, which is a bottom inset.
                Toast(text: $model.notice, identifier: "followup.notice")
            }
            // The web UI's bubble, above the composer as its joystick is. A session started
            // from here threads under this one, as the bubble's `parent_session_id` does, and
            // carries this page, as the bubble carries the page it was typed on.
            .quickRouterCorner(parent: model.isPlaceholder ? nil : model.id, page: model.detail.map { QuickRouterPage.session($0.session, url: app.webURL(for: model.id)) })
            // From the first frame, not after the session's read: a person who already knows
            // what to say types while the page loads. A placeholder page (a start not yet
            // answered) has no session to keep a draft for, so it waits for its id.
            .safeAreaInset(edge: .bottom) {
                if !model.isPlaceholder, SessionDetail.showsComposer(model.detail, readFailed: model.error != nil) { composer }
            }
            .refreshable { await model.load() }
            .task {
                model.report = { [weak app] error in app?.noteError(error) }
                // Opening marks the session's notifications read: the Inbox badge follows.
                model.onOpened = { [weak app] in Task { await app?.refreshUnreadCount() } }
                if app.fixtureOpensPanels {
                    app.fixtureOpensPanels = false
                    fixtureOpensPanels = true
                }
                if let section = app.fixtureSection {
                    app.fixtureSection = nil
                    fixtureSection = section
                }
                if app.fixtureOpensFullScreen {
                    app.fixtureOpensFullScreen = false
                    fixtureFullScreen = true
                }
                await model.load()
                if app.fixtureAttachesFile {
                    app.fixtureAttachesFile = false
                    model.attach([MessageAttachment(filename: "deploy.log", mediaType: "text/plain", data: Data("failed at step 3\n".utf8))])
                }
                if app.fixtureOpensPrompt, let prompt = model.prompts.first {
                    app.fixtureOpensPrompt = false
                    answering = prompt
                }
                if app.fixtureOpensCustomSnooze {
                    app.fixtureOpensCustomSnooze = false
                    customSnoozing = true
                }
                if app.fixtureTypesSlash {
                    app.fixtureTypesSlash = false
                    model.draft = "/"
                }
                if let kind = app.fixtureOpensCatalog {
                    app.fixtureOpensCatalog = nil
                    editingCatalog = kind
                }
            }
            .onDisappear {
                // The full-screen transcript covers the page without leaving it.
                guard !readingFullScreen else { return }
                // What changed here (a star, a snooze, a restore) shows on the list behind.
                Task { await app.sessionChanged() }
            }
    }

    /// The agent root the title carries: only while the header's own chip is out of sight.
    private var titleAgentRoot: String? {
        guard !model.isPlaceholder else { return nil }
        return TitleAgentRoot.shown(
            root: model.detail?.session.agentRoot,
            chipBottom: rootChipBottom.map(Double.init),
            topEdge: Double(max(stripBottom, scrollTop))
        )
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        // The title, and under it the agent root once the header has scrolled away.
        ToolbarItem(placement: .principal) {
            TitleWithAgentRoot(
                title: model.isPlaceholder ? "Starting…" : "#\(model.id)",
                root: titleAgentRoot
            )
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if let session = model.detail?.session {
                actionsMenu(session)
                if session.status == .archived {
                    Button {
                        Task { await model.apply("Restored from trash", optimistic: { $0.expectRestored() }) { try await $0.unarchive(session.id) } }
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                    }
                    .accessibilityLabel("Restore from Trash")
                    .accessibilityIdentifier("detail.restore")
                } else {
                    // The page closes at the tap (`undoable` is set at once, and the board behind
                    // offers Undo); a refusal shows over the board, which is then in front. The
                    // page knows what is queued, so one with messages waiting asks here first,
                    // as the web UI's *Archive anyway* does, rather than leaving and coming back.
                    Button(role: .destructive) {
                        if model.queue.isEmpty { Task { await app.trash(session) } } else { app.queuedTrash = session }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("Move to trash")
                    .accessibilityIdentifier("detail.archive")
                }
            }
        }
    }

    // MARK: - Sections

    /// A chip's jump: the section's top under the strip, its folded row opened, and the chip lit
    /// until the reader scrolls on. The transcript's chip goes to the newest message.
    private func jump(to section: SessionPageSection, _ proxy: ScrollViewProxy) {
        jumpedTo = section
        jumping = true
        jumps += 1
        let jump = jumps
        switch section {
        case .hierarchy: opensHierarchy += 1
        case .humanMessages: opensHumanMessages += 1
        case .overview, .transcript: break
        }
        readingTranscript = section == .transcript
        if section == .transcript {
            // The newest message, as the web UI's transcript opens: not the first of a hundred.
            Task { @MainActor in
                await settleAtEnd(proxy, anchor: Self.endAnchor, endY: { endY }, reached: { atEnd })
                if jumps == jump { jumping = false }
            }
        } else {
            withAnimation(.snappy(duration: 0.35)) {
                proxy.scrollTo(section.anchor, anchor: .top)
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(700))
                if jumps == jump { jumping = false }
            }
        }
        Haptics.selection()
    }

    /// The transcript over everything else, opened at the message being read on the page, or at
    /// the newest when the page has not been scrolled down to the transcript (it opens on the
    /// summary): the first of a hundred messages is nobody's place in it.
    private func openFullScreen() {
        let inTranscript = reachedSections.contains(.transcript) || !pageReading.above.isEmpty
        fullScreenReading = ReadingPosition(start: inTranscript ? pageReading.target(in: shownMessages) : nil)
        readingFullScreen = true
    }

    /// The messages the conversation draws at the chosen level.
    private var shownMessages: [ConversationMessage] {
        model.shownConversation?.messages(at: level) ?? []
    }

    // MARK: - Waiting banners

    /// A banner's one control: the call the server named, made the way the rest of the page
    /// makes it.
    private func perform(_ action: WaitingBanner.Action) {
        let id = model.id
        switch action {
        case let .updateSchedulingClass(_, priority):
            act { await model.reschedule(priority: priority) }
        case let .forceStart(_, victim, confirm):
            // Force stops somebody else's turn, so it is confirmed first, as on the web.
            forcing = (victim, confirm)
        case let .followUp(_, prompt):
            act { await model.run { try await $0.followUp(id, prompt: prompt).message } }
        case let .openInBrowser(_, path):
            if let url = app.webURL(path: path) { openURL(url) }
        }
    }

    /// One banner action at a time.
    private func act(_ work: @escaping @MainActor () async -> Void) {
        guard !acting else { return }
        acting = true
        Task {
            await work()
            acting = false
        }
    }

    // MARK: - Model and artifacts

    @ViewBuilder
    private var modelSheet: some View {
        if let session = model.detail?.session {
            ModelPickerSheet(session: session) { id in
                Task { await model.apply("Model: \(id)", optimistic: { $0.expectModel(id) }) { try await $0.updateModel(session.id, model: id) } }
            }
        }
    }

    @ViewBuilder
    private func catalogSheet(_ kind: CatalogKind) -> some View {
        if let session = model.detail?.session {
            CatalogEditorSheet(kind: kind, initial: kind.selection(in: session)) { values in
                var needsAuthorizing: [String] = []
                let saved = await model.apply("\(kind.label) updated — from the next turn") { api in
                    let change = try await api.updateSelection(session.id, kind, to: values)
                    needsAuthorizing = change.needsAuthorizing
                    return change.session
                }
                if saved, !needsAuthorizing.isEmpty {
                    // The server may park the session until these are authorized, which is a
                    // browser step (the MCP OAuth flow): offer the session's web page, once the
                    // editor has gone — an alert asked for while a sheet closes is dropped.
                    model.notice = "Updated. Needs authorizing in the browser: \(needsAuthorizing.joined(separator: ", "))"
                    pendingAuthorizing = needsAuthorizing
                }
                return saved
            }
        }
    }

    // MARK: - Header

    /// The web UI's phone header: the title, then one wrapping line of chips — status,
    /// priority, agent root, id and age, each PR, visibility — and one line of what runs it.
    private func header(_ detail: SessionDetail) -> some View {
        let session = detail.session
        return VStack(alignment: .leading, spacing: 7) {
            Text(session.displayTitle)
                .font(.system(.title3, weight: .semibold))
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("detail.title")
            FlowLayout(spacing: 6, rowSpacing: 6) {
                StatusBadge(status: session.status)
                    .accessibilityIdentifier("detail.status")
                if session.isPriority {
                    Text("Priority")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .foregroundStyle(Theme.danger)
                        .background(Theme.danger.opacity(0.12), in: Capsule())
                }
                // The metadata block's root key, beside the status so it reads at a glance.
                if let root = session.agentRoot, !root.isEmpty {
                    // A glyph ahead of the name, so the root does not read as part of the mono id.
                    HStack(spacing: 4) {
                        Image(systemName: "square.stack.3d.up")
                            .font(.caption2.weight(.semibold))
                        Text(verbatim: root)
                            .font(Theme.mono.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .foregroundStyle(Theme.inkSoft)
                    .background(Theme.well, in: Capsule())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Agent root \(root)")
                    .accessibilityIdentifier("detail.agentRoot")
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { rootChipBottom = $0 }
                }
                Text(verbatim: idAndAge(session))
                    .font(Theme.mono)
                    .foregroundStyle(Theme.inkMute)
                // The web header's `session_cost_badge`: muted, beside the id, nothing for zero
                // (a session not swept yet is not free). Three places under a dollar, as the web.
                if let cost = model.cost, cost > 0 {
                    Text(cost, format: .currency(code: "USD").precision(.fractionLength(cost < 1 ? 3 : 2)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Theme.inkMute)
                        .accessibilityLabel("Estimated inference cost \(cost.formatted(.currency(code: "USD")))")
                        .accessibilityHint("At current list prices, from Zimmer's own ledger. See Costs.")
                        .accessibilityIdentifier("detail.cost")
                }
                ForEach(session.pullRequests.reversed()) { PullRequestChip(pullRequest: $0, compact: true) }
                VisibilityLabel(session: session)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.snooze)
                TrashExpiryLabel(session: session, withTime: true)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.inkSoft)
                    .accessibilityIdentifier("detail.trashexpiry")
            }
            metadataLine(session)
        }
        .padding(.top, 2)
    }

    private func idAndAge(_ session: SessionSummary) -> String {
        guard let date = session.updatedAt ?? session.createdAt else { return "#\(session.id)" }
        return "#\(session.id) · \(Format.age(date))"
    }

    /// Runtime · model · effort — the web UI's metadata block, on one quiet line. The root
    /// is a chip beside the status.
    @ViewBuilder
    private func metadataLine(_ session: SessionSummary) -> some View {
        let line = metadataParts(session).joined(separator: " · ")
        if !line.isEmpty {
            // One Text, so a long line wraps as a sentence rather than as two columns.
            Text(verbatim: line)
                .font(.caption)
                .foregroundStyle(Theme.inkSoft)
                .lineLimit(2)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("detail.metadata")
        }
    }

    private func metadataParts(_ session: SessionSummary) -> [String] {
        var parts: [String] = []
        if let runtime = session.agentRuntime { parts.append(runtime) }
        if let model = session.model { parts.append(Format.modelName(model)) }
        if let effort = session.effort?.level { parts.append("effort \(effort)") }
        // The web metadata block's "Context window", read-only here (no route edits it), and
        // only when it was set: the column default on every Claude Code session is not news.
        if session.agentRuntime == "claude_code", let window = session.autoCompactWindow, window != NewSessionRequest.defaultAutoCompactWindow {
            parts.append("compacts at \(window.formatted()) tokens")
        }
        return parts
    }

    // MARK: - Actions

    /// The web UI's mobile "Session actions" sheet, as a menu, in its order; then the
    /// settings its desktop metadata block edits.
    private func actionsMenu(_ session: SessionSummary) -> some View {
        Menu {
            if let pr = session.mergeablePullRequest {
                Section {
                    Button { confirmingMerge = true } label: {
                        Label("Merge \(pr.label)", systemImage: "arrow.triangle.merge")
                    }
                }
            }
            Section {
                Button { app.openQuickRouter(from: session) } label: { Label("Quick Router", systemImage: "sparkles") }
                Button { editing = .notes } label: { Label("Edit Notes", systemImage: "note.text") }
                Button { showingLogs = true } label: { Label("Show Logs", systemImage: "doc.plaintext") }
                Button { showingSubagents = true } label: { Label("Subagents", systemImage: "person.2") }
                if session.pullRequests.count == 1, let pr = session.pullRequests.first {
                    Button { openURL(pr.url) } label: { Label("View PR \(pr.label)", systemImage: "arrow.triangle.pull") }
                } else if !session.pullRequests.isEmpty {
                    Menu {
                        ForEach(session.pullRequests.reversed()) { pr in
                            Button("\(pr.label) (\(pr.state?.capitalized ?? "Unknown"))") { openURL(pr.url) }
                        }
                    } label: {
                        Label("View PR (\(session.pullRequests.count))", systemImage: "arrow.triangle.pull")
                    }
                }
            }
            Section {
                if session.boardVisibility == .visible {
                    Menu {
                        ForEach(VisibilityChange.snoozePresets()) { preset in
                            Button(preset.label) {
                                let until = preset.until.formatted(date: .abbreviated, time: .shortened)
                                Task { await model.apply("Snoozed until \(until)", optimistic: { $0.expect(.snoozed(until: preset.until)) }) { try await $0.setVisibility(session.id, .snoozed(until: preset.until)) } }
                            }
                        }
                        Button("Custom…") { customSnoozing = true }
                    } label: {
                        Label("Snooze until…", systemImage: "moon.zzz")
                    }
                    Button {
                        Task { await model.apply("Hidden", optimistic: { $0.expect(.hidden) }) { try await $0.setVisibility(session.id, .hidden) } }
                    } label: {
                        Label("Hide", systemImage: "eye.slash")
                    }
                    Button {
                        Task { await model.apply("Moved to the backlog", optimistic: { $0.expect(.backlogged) }) { try await $0.setVisibility(session.id, .backlogged) } }
                    } label: {
                        Label("Move to backlog", systemImage: "archivebox")
                    }
                } else {
                    Button {
                        Task { await model.apply("Back on the board", optimistic: { $0.expect(.visible) }) { try await $0.setVisibility(session.id, .visible) } }
                    } label: {
                        Label("Put back on the board", systemImage: "eye")
                    }
                    if session.boardVisibility != .backlogged {
                        Button {
                            Task { await model.apply("Moved to the backlog", optimistic: { $0.expect(.backlogged) }) { try await $0.setVisibility(session.id, .backlogged) } }
                        } label: {
                            Label("Move to backlog", systemImage: "archivebox")
                        }
                    }
                }
                carplayFitMenu(session)
                Button {
                    Task { await model.run { try await $0.refreshTranscript(session.id) } }
                } label: {
                    Label("Refresh Transcript", systemImage: "arrow.triangle.2.circlepath")
                }
                Button {
                    Task { await model.copyTranscript() }
                } label: {
                    Label("Copy Transcript", systemImage: "doc.on.doc")
                }
                if session.status == .running {
                    Button {
                        Task { await model.apply("Paused", optimistic: { $0.expectPaused() }) { try await $0.pause(session.id) } }
                    } label: {
                        Label("Pause Session", systemImage: "pause.circle")
                    }
                }
                if session.status == .waiting {
                    Button {
                        Task { await model.run { try await $0.startNow(session.id) } }
                    } label: {
                        Label("Start Now", systemImage: "play.circle")
                    }
                }
                if session.status == .failed || session.status == .needsInput {
                    Button {
                        // A failed session restarts at once; one waiting on you is taken over,
                        // so the web UI asks first.
                        if let confirmation = session.restartConfirmation(transcriptPresent: model.conversation.map { $0.total > 0 }) {
                            confirmingRestart = confirmation
                        } else {
                            Task { await model.apply("Restarted", optimistic: { $0.expectRestarted() }) { try await $0.restart(session.id) } }
                        }
                    } label: {
                        Label("Restart Session", systemImage: "arrow.clockwise.circle")
                    }
                }
            }
            Section {
                Button {
                    newTitle = session.title ?? ""
                    renaming = true
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
                Button { editing = .goal } label: { Label("Modify Goal", systemImage: "flag") }
                Button { choosingModel = true } label: { Label("Model: \(session.model ?? "default")", systemImage: "cpu") }
                // One submenu, so the menu stays short enough that its last items show; each
                // item named as the web page's editors are. The page's rows are the main way in.
                Menu {
                    ForEach(CatalogKind.allCases) { kind in
                        Button { editingCatalog = kind } label: {
                            Label("Modify \(kind.label) (\(kind.selection(in: session).count))", systemImage: kind.symbol)
                        }
                    }
                } label: {
                    Label("Modify MCP Servers, Skills, Hooks, Plugins", systemImage: "puzzlepiece.extension")
                }
                if let effort = session.effort, !effort.levels.isEmpty {
                    let modelDefault = effort.default.map { "Model default (\($0))" } ?? "Model default"
                    Menu {
                        Button {
                            Task { await model.apply("Effort: model default", optimistic: { $0.expectEffort(nil) }) { try await $0.updateEffort(session.id, effort: nil) } }
                        } label: {
                            choiceLabel(modelDefault, selected: !effort.isExplicit)
                        }
                        ForEach(effort.levels, id: \.self) { level in
                            Button {
                                Task { await model.apply("Effort: \(level)", optimistic: { $0.expectEffort(level) }) { try await $0.updateEffort(session.id, effort: level) } }
                            } label: {
                                choiceLabel(level, selected: effort.isExplicit && effort.level == level)
                            }
                        }
                    } label: {
                        Label("Effort: \(effort.level ?? "default")", systemImage: "gauge.with.dots.needle.50percent")
                    }
                }
                // The web page's class select and precedence field, beside each other as there.
                Menu {
                    ForEach(SchedulingClassChoice.allCases) { choice in
                        Button {
                            choose(choice, for: session)
                        } label: {
                            choiceLabel(session.schedulingClassLabel(choice), selected: session.schedulingClassChoice == choice)
                        }
                    }
                } label: {
                    Label("Scheduling class: \(session.priorityClass ?? "priority")", systemImage: "clock")
                }
                Button {
                    // Opens on the value in force, as the web field does.
                    newPrecedence = session.precedence.map(String.init) ?? ""
                    editingPrecedence = true
                } label: {
                    Label("Precedence: \(session.precedence.map(String.init) ?? "—")", systemImage: "list.number")
                }
                heartbeatMenu(session)
                if model.detail?.statusSummary?.summary == nil {
                    Button {
                        Task { await model.run { try await $0.regenerateStatusSummary(session.id) } }
                    } label: {
                        Label("Generate Status Summary", systemImage: "text.badge.star")
                    }
                }
                if let url = app.webURL(for: session.id) {
                    Button { openURL(url) } label: { Label("Open in browser", systemImage: "safari") }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("Session actions")
        .accessibilityIdentifier("detail.actions")
    }

    /// The web sheet's *CarPlay fit* item: whether what this session needs next can be done by
    /// voice from a car, with the reason, set by hand as a `human` mark, or cleared. Its first
    /// row says what stands — the server's line, stale or not — so the menu is also where it is read.
    private func carplayFitMenu(_ session: SessionSummary) -> some View {
        let current = session.currentCarplayFit
        return Menu {
            Button("Now: \(session.carplayFitSummary ?? "untagged")") {}
                .disabled(true)
            ForEach(CarplayFit.allCases) { fit in
                Menu {
                    Button("No reason given") { Task { await model.setCarplayFit(.mark(fit, reason: nil)) } }
                    ForEach(fit.reasons) { reason in
                        Button(reason.label) { Task { await model.setCarplayFit(.mark(fit, reason: reason)) } }
                    }
                } label: {
                    Label(fit.label, systemImage: current == fit ? "checkmark" : fit.systemImage)
                }
            }
            if session.carplayFit != nil {
                Button(role: .destructive) {
                    Task { await model.setCarplayFit(.clear) }
                } label: {
                    Label("Clear", systemImage: "xmark.circle")
                }
            }
        } label: {
            Label(current.map { "CarPlay fit: \($0.label)" } ?? "CarPlay fit", systemImage: current?.systemImage ?? "car")
        }
    }

    /// The web UI's heart and its popout: on or off, and "Beat every" from its intervals. When
    /// on, a session waiting for input is nudged to keep working toward its goal on that
    /// cadence. A new interval leaves the heartbeat on or off, as the popout's select does.
    private func heartbeatMenu(_ session: SessionSummary) -> some View {
        let enabled = session.heartbeatEnabled ?? false
        let interval = Binding<Int>(
            get: { session.heartbeatInterval },
            set: { seconds in
                Task {
                    await model.apply("Heartbeat every \(HeartbeatInterval.label(for: seconds))", optimistic: { $0.expectHeartbeat(everySeconds: seconds) }) { try await $0.setHeartbeatInterval(session.id, seconds: seconds) }
                }
            }
        )
        return Menu {
            Button {
                Task { await model.apply(enabled ? "Heartbeat off" : "Heartbeat on", optimistic: { $0.expectHeartbeat(enabled: !enabled) }) { try await $0.setHeartbeat(session.id, enabled: !enabled) } }
            } label: {
                Label(enabled ? "Turn Off" : "Turn On", systemImage: enabled ? "heart.slash" : "heart")
            }
            Picker("Beat every", selection: interval) {
                ForEach(HeartbeatInterval.choices(including: session.heartbeatInterval)) { option in
                    Text(option.label).tag(option.seconds)
                }
            }
            .pickerStyle(.menu)
        } label: {
            Label(
                enabled ? "Heartbeat: every \(HeartbeatInterval.label(for: session.heartbeatInterval))" : "Heartbeat: off",
                systemImage: enabled ? "heart.fill" : "heart"
            )
        }
    }

    /// One of the class select's options, sent as the web select sends it: the class alone, the
    /// precedence left as it is. The one already chosen changes nothing. A change that makes a
    /// waiting session priority starts it, as the server's PATCH does on any change into
    /// priority. The banner's promotion and its head-of-the-queue demotion are other paths.
    private func choose(_ choice: SchedulingClassChoice, for session: SessionSummary) {
        guard choice != session.schedulingClassChoice else { return }
        Task { await model.setSchedulingClass(choice) }
    }

    @ViewBuilder
    private func choiceLabel(_ text: String, selected: Bool) -> some View {
        if selected { Label(text, systemImage: "checkmark") } else { Text(text) }
    }

    // MARK: - Conversation

    /// The conversation, each message telling `reading` when it scrolls above `edge`: the page's
    /// and the full-screen transcript's, the same section in both.
    private func conversationSection(_ conversation: Conversation, edge: CGFloat, reading: ReadingPosition) -> some View {
        let shown = conversation.messages(at: level)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Conversation").themeLabel()
                Text(verbatim: "\(conversation.total)")
                    .font(Theme.label(11).monospacedDigit())
                    .foregroundStyle(Theme.inkMute)
                Spacer()
                if conversation.messages.contains(where: \.isToolTraffic) {
                    // The web UI's log-level select, on the conversation: Minimal, Condensed,
                    // Verbose. Its fourth level, Show Logs, is the logs screen in the menu.
                    Picker("Detail", selection: $level) {
                        ForEach(ConversationLevel.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .font(.caption.weight(.medium))
                    .tint(Theme.accent)
                    .accessibilityIdentifier("detail.level")
                }
            }
            .padding(.top, 6)
            .padding(.bottom, 4)
            if conversation.truncated {
                // The web UI reads the transcript back as you scroll up; here a tap reads a
                // hundred more each time, back to the first message.
                HStack(spacing: 6) {
                    Text("The last \(conversation.total - conversation.firstPosition) of \(conversation.total).")
                    if conversation.firstPosition > 0 {
                        Button("Show earlier") { Task { await model.showEarlier() } }
                            .disabled(model.isLoadingEarlier)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.accent)
                            .accessibilityIdentifier("detail.earlier")
                    }
                }
                .font(.caption)
                .foregroundStyle(Theme.inkMute)
                .padding(.bottom, 4)
            }
            if conversation.messages.isEmpty {
                Text("No transcript yet.").font(.subheadline).foregroundStyle(Theme.inkMute).padding(.vertical, 8)
            }
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, message in
                if index > 0 { Theme.rule.frame(height: 1).padding(.vertical, 8) }
                // Copy Whole Message and Fork from Here. A press on one of its blocks opens that
                // block's menu, which copies the block and carries these too; a press between
                // blocks, or on a folded line, opens the message's own.
                MessageBubble(message: message, folded: level.foldsToolTraffic)
                    .contextMenu { BlockCopyMenu(copies: []) }
                    .environment(\.messageMenu, messageMenu(message))
                    .id(ReadingPosition.anchor(message.id))
                    .tracksReading(message.id, edge: edge, in: reading)
            }
        }
    }

    /// What a block's long-press menu offers for `message` beside the block's own copy.
    private func messageMenu(_ message: ConversationMessage) -> MessageMenu {
        MessageMenu(message: message, forking: message.transcriptIndex == nil ? nil : $forking)
    }

    // MARK: - Composer

    private var composer: some View {
        let running = model.detail?.session.status == .running
        let commands = slashMatches
        return VStack(spacing: 6) {
            if !commands.isEmpty {
                // The web composer's "/" typeahead, in the quick replies' place while it is open.
                SlashCommandList(matches: commands) { command in
                    model.draft = SlashCommand.inserting(command, into: model.draft)
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Self.quickReplies, id: \.self) { reply in
                            Button { model.draft = reply } label: {
                                Pill(compact: true) { Text(reply) }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, Theme.margin)
                }
                .padding(.horizontal, -Theme.margin)
            }
            if !model.attachments.isEmpty {
                AttachmentChips(attachments: $model.attachments)
            }
            HStack(alignment: .bottom, spacing: 8) {
                AttachMenu { model.attach($0, problems: $1) }
                // The hint lives in the placeholder: a running turn queues, and a touch and
                // hold on the button sends now instead.
                // Before the read, whether a turn is running is not known: a neutral word.
                TextField(model.detail == nil ? "Message" : running ? "Queue message · hold send for now" : "Send message", text: $model.draft, axis: .vertical)
                    .lineLimit(1...5)
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).strokeBorder(Theme.rule, lineWidth: 1))
                    .accessibilityIdentifier("followup.field")
                Button {
                    Task { await model.send() }
                } label: {
                    Image(systemName: running ? "text.badge.plus" : "arrow.up")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(canSend ? Color.white : Theme.inkMute)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(canSend ? Theme.accentFill : Theme.well))
                        .contentTransition(.symbolEffect(.replace))
                        .animation(.snappy(duration: 0.2), value: canSend)
                }
                .disabled(!canSend)
                .accessibilityLabel(running ? "Queue" : "Send")
                .accessibilityHint(running ? "Touch and hold to send now, ending the current turn." : "")
                .accessibilityIdentifier("followup.send")
                .contextMenu {
                    if running {
                        Button {
                            Task { await model.send(now: true) }
                        } label: {
                            Label("Send Now — ends the current turn", systemImage: "bolt.fill")
                        }
                        Button {
                            Task { await model.send(separate: true) }
                        } label: {
                            Label("Queue as a Separate Message", systemImage: "text.append")
                        }
                    }
                }
            }
        }
        .padding(.horizontal, Theme.margin)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background {
            Theme.ground
                .overlay(alignment: .top) { Theme.rule.frame(height: 1) }
                .ignoresSafeArea(edges: .bottom)
        }
    }

    /// The session's skills matching a "/" being typed at the end of the draft; none otherwise.
    private var slashMatches: [SlashCommand] {
        guard let query = SlashCommand.query(in: model.draft) else { return [] }
        return SlashCommand.matches(query, in: model.slashCommands)
    }

    private var canSend: Bool {
        SessionDetail.canSend(model.draft, detail: model.detail)
    }
}

/// "Where things stand": the one card that leads the page, with a gold rule down its edge.
/// Under the text, how fresh it is — the web UI's "up to date as of …" or "3 messages
/// since summary generated" — and Regenerate as a glyph.
private struct SummaryCard: View {
    /// Nil, or without a summary, when none has been written: the card says so.
    let status: StatusSummary?
    /// What the session is doing: what the card says when there is no summary turns on it.
    let sessionStatus: SessionStatus
    /// The conversation has been read and holds nothing: there is nothing to summarize.
    let conversationIsEmpty: Bool
    /// Nil while there is no conversation to read.
    let readTranscript: (() -> Void)?
    let regenerate: () -> Void

    private var summary: String? {
        guard let text = status?.summary, !text.isEmpty else { return nil }
        return text
    }

    private var generating: Bool { status?.generating == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Where things stand").themeLabel()
                Spacer()
                if generating {
                    ProgressView().controlSize(.mini)
                } else {
                    Button(action: regenerate) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                    }
                    .accessibilityLabel(summary == nil ? "Generate" : "Regenerate")
                    .accessibilityIdentifier("detail.summary.regenerate")
                }
            }
            if let summary {
                // Markdown, drawn as the transcript draws it, as the web's Status panel does:
                // its links open on a tap and offer Copy Link on a long press.
                MarkdownText(blocks: MarkdownBlock.blocks(of: summary))
                    .fixedSize(horizontal: false, vertical: true)
            } else if generating {
                Text("Writing a status summary…").font(.callout).foregroundStyle(Theme.inkSoft)
            } else {
                // Written automatically when the session comes to rest (needs input, failed);
                // until then the transcript, a tap below, is where things stand.
                Text(emptyText)
                    .font(.callout)
                    .foregroundStyle(Theme.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("detail.summary.empty")
            }
            if let error = status?.error, !generating {
                Text("The last attempt failed: \(error)").font(.caption).foregroundStyle(Theme.warning)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if summary != nil, let freshness {
                    Text(freshness)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(status?.isCurrent ?? true ? Theme.inkMute : Theme.warning)
                }
                Spacer(minLength: 0)
                if let readTranscript {
                    Button(action: readTranscript) {
                        Label("Newest message", systemImage: "arrow.down.to.line")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.accent)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Reads the transcript from its newest message")
                    .accessibilityIdentifier("detail.summary.transcript")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 10)
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .themeCard(radius: Theme.smallRadius)
        .overlay(alignment: .leading) {
            Theme.gold.frame(width: 3).padding(.vertical, 12)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("detail.summary")
    }

    /// Why there is no summary, in the web Status panel's terms: an attempt that failed (its
    /// reason is the line below), a session still going (one is written when it stops), or one at
    /// rest that has none — *Generate* writes it.
    private var emptyText: String {
        if status?.error != nil { return "No summary yet." }
        if conversationIsEmpty { return "Nothing to summarize yet." }
        switch sessionStatus {
        case .running, .waiting: return "No summary yet. Zimmer writes one when the session stops."
        default: return "No summary yet. Generate one with the button above."
        }
    }

    private var freshness: String? {
        let since = status?.messagesSinceGenerated ?? 0
        let age = status?.generatedAt.map { "as of \(Format.age($0))" }
        switch (since, age) {
        case (0, let age?): return age
        case (0, nil): return nil
        case (let n, let age?): return "\(age) · \(n) new since"
        case (let n, nil): return "\(n) new since"
        }
    }
}

/// Why a failed session failed: the web UI's failure details, which its phone layout keeps
/// above the panels. Reason, exception, exit status.
private struct FailureCard: View {
    let failure: SessionMetadata

    var body: some View {
        let colors = Theme.status(.failed)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Why it failed").themeLabel(color: colors.text)
                if let reason = failure.failureReason {
                    Text(reason.replacingOccurrences(of: "_", with: " ")).font(Theme.label(11)).foregroundStyle(colors.text)
                }
                if let status = failure.exitStatus {
                    Text(verbatim: "· exit \(status)").font(Theme.label(11).monospacedDigit()).foregroundStyle(colors.text)
                }
            }
            if let message = failure.exceptionMessage {
                Text(message).font(.subheadline).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if let kind = failure.exceptionClass {
                Text(kind).font(Theme.mono).foregroundStyle(Theme.inkSoft)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .themeCard(radius: Theme.smallRadius, fill: colors.fill)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("detail.failure")
    }
}

/// A sheet with one text editor: the notes. Save closes it at once; the page behind shows the
/// text saved, and a refusal over it with the text as it was.
private struct TextEditSheet: View {
    let title: String
    let placeholder: String
    let initial: String
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            ZStack(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder).foregroundStyle(Theme.inkMute).padding(.top, 8).padding(.leading, 5)
                }
                TextEditor(text: $text)
                    .scrollContentBackground(.hidden)
                    .focused($focused)
                    .accessibilityIdentifier("edit.text")
            }
            .padding(12)
            .themeCard(radius: Theme.smallRadius)
            .padding()
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Theme.ground)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        save(text.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                    .accessibilityIdentifier("edit.save")
                }
            }
            .onAppear {
                text = initial
                focused = true
            }
        }
        .presentationDetents([.medium, .large])
    }
}

struct MessageBubble: View {
    let message: ConversationMessage
    /// Tool traffic cut to a line: the Condensed level.
    var folded = false

    var body: some View {
        let fromAgent = message.role == .assistant
        let folds = message.isToolTraffic && folded
        // Parsed once, for the text and for what has to stay reachable inside it.
        let blocks = folds ? [] : MarkdownBlock.blocks(of: message.content)
        // A Copy button or a link's long-press menu has to be reachable on its own.
        let hasControls = blocks.containsCode || blocks.containsLink
        VStack(alignment: fromAgent ? .leading : .trailing, spacing: 3) {
            HStack(spacing: 4) {
                Text(message.isToolTraffic ? "Tool" : (fromAgent ? "Agent" : "You"))
                if let date = message.timestamp {
                    // Not uppercased with the label: "41m", not "41M".
                    Text(verbatim: "· \(Format.age(date))").monospacedDigit().textCase(nil)
                }
            }
            .themeLabel(size: 10, color: Theme.inkMute)
            Group {
                if folds {
                    Text(message.condensedLine)
                        .font(Theme.mono)
                        .foregroundStyle(Theme.inkSoft)
                        .lineLimit(1)
                } else if message.isToolTraffic {
                    // The server writes tool traffic as markdown too (`**Using tool: Bash**`
                    // over a fenced block), so it renders the same way, in the monospaced face.
                    MarkdownText(blocks: blocks, monospaced: true, proseColor: Theme.inkSoft)
                } else {
                    MarkdownText(blocks: blocks)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, fromAgent && !message.isToolTraffic ? 0 : 12)
            .padding(.vertical, fromAgent && !message.isToolTraffic ? 0 : 8)
            .background(bubble(fromAgent: fromAgent))
        }
        // A reply from you sits to the right and stops short of the far edge, as in Messages.
        .padding(.leading, fromAgent ? 0 : 36)
        .frame(maxWidth: .infinity, alignment: fromAgent ? .leading : .trailing)
        // One element to VoiceOver, unless a Copy button or a link has to be reachable.
        .accessibilityElement(children: hasControls ? .contain : .combine)
        .accessibilityIdentifier("detail.message.\(message.id)")
    }

    /// The agent's words as plain text, as Motet draws prose; yours on the accent's wash;
    /// tool traffic in a quiet well.
    @ViewBuilder
    private func bubble(fromAgent: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.smallRadius, style: .continuous)
        if message.isToolTraffic {
            shape.fill(Theme.well)
        } else if fromAgent {
            Color.clear
        } else {
            shape.fill(Theme.accent.opacity(0.14))
        }
    }
}

/// What a session's page shows while the server is still being asked to start it: the title
/// the start was given and where it stands. A start that failed says why, with *Try again*
/// and *Edit* (the words back in the Quick Router).
struct PendingStartHeader: View {
    let start: PendingStart
    let retry: () -> Void
    /// Nil for a start whose words are not the Quick Router's to take back.
    let edit: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(start.title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(Theme.ink)
            switch start.state {
            case .starting, .started:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Starting the session…")
                        .font(.subheadline)
                        .foregroundStyle(Theme.inkSoft)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("start.pending")
            case let .failed(error):
                VStack(alignment: .leading, spacing: 8) {
                    Text("The session did not start.")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.danger)
                    Text(error.userMessage)
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink)
                    // Plain buttons, as the toasts' Undo is: a styled button inside this card
                    // is not reachable by identifier from a UI test.
                    HStack(spacing: 18) {
                        Button("Try again", action: retry)
                            .foregroundStyle(Theme.accent)
                            .accessibilityIdentifier("start.retry")
                        if let edit {
                            Button("Edit", action: edit)
                                .foregroundStyle(Theme.accent)
                                .accessibilityIdentifier("start.edit")
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.top, 2)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: Theme.smallRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.smallRadius, style: .continuous).strokeBorder(Theme.danger.opacity(0.4)))
                // The card contains its buttons, as the toasts contain theirs: each stays
                // reachable by its own identifier.
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("start.failed")
            }
        }
        .padding(.top, 4)
    }
}

/// A message of yours on its way: drawn as your bubbles are, with where it stands under it.
/// One that was not sent keeps its words and offers *Try again* and *Edit*.
struct OutgoingBubble: View {
    let message: OutgoingMessage
    let retry: (() -> Void)?
    let edit: (() -> Void)?

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Text("You").themeLabel(size: 10, color: Theme.inkMute)
            MarkdownText(blocks: MarkdownBlock.blocks(of: message.content))
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: Theme.smallRadius, style: .continuous).fill(Theme.accent.opacity(message.isFailed ? 0.06 : 0.14)))
                .opacity(message.state == .sending ? 0.75 : 1)
            HStack(spacing: 10) {
                switch message.state {
                case .sending:
                    Text(message.attachmentCount > 0 ? "Sending with \(message.attachmentCount) attached…" : "Sending…")
                case .delivered:
                    Text(message.now ? "Sent now" : "Sent")
                case .queued:
                    Text("Queued behind the current turn")
                case let .failed(reason):
                    Text(reason.isEmpty ? "Not sent" : "Not sent — \(reason)")
                        .foregroundStyle(Theme.danger)
                        .lineLimit(3)
                    if let retry { Button("Try again", action: retry).accessibilityIdentifier("outgoing.retry") }
                    if let edit { Button("Edit", action: edit).accessibilityIdentifier("outgoing.edit") }
                }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(Theme.inkMute)
        }
        .padding(.leading, 36)
        .padding(.top, 8)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(message.isFailed ? "outgoing.failed" : "outgoing.\(message.state == .sending ? "sending" : "sent")")
    }
}
