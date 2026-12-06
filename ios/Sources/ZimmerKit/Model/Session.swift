import Foundation

/// A session's lifecycle state, as `Session#status` reports it.
///
/// `unknown` keeps an older app working against a newer server: TestFlight ships minutes
/// after a merge, so a status added to the server later must decode rather than fail the
/// whole list.
public enum SessionStatus: Hashable, Sendable, Codable, CaseIterable {
    case waiting
    case running
    case needsInput
    case failed
    case archived
    case unknown(String)

    public static let allCases: [SessionStatus] = [.waiting, .running, .needsInput, .failed, .archived]

    public init(rawValue: String) {
        switch rawValue {
        case "waiting": self = .waiting
        case "running": self = .running
        case "needs_input": self = .needsInput
        case "failed": self = .failed
        case "archived": self = .archived
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .waiting: return "waiting"
        case .running: return "running"
        case .needsInput: return "needs_input"
        case .failed: return "failed"
        case .archived: return "archived"
        case let .unknown(raw): return raw
        }
    }

    public init(from decoder: Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// The words on screen and in speech.
    public var label: String {
        switch self {
        case .waiting: return "Waiting"
        case .running: return "Running"
        case .needsInput: return "Needs input"
        case .failed: return "Failed"
        case .archived: return "Archived"
        case let .unknown(raw): return raw.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// Lower sorts first. Needs input above all: it is the only status that is waiting on
    /// the person holding the phone.
    public var urgency: Int {
        switch self {
        case .needsInput: return 0
        case .failed: return 1
        case .running: return 2
        case .waiting: return 3
        case .unknown: return 4
        case .archived: return 5
        }
    }
}

/// One row of `GET /api/v1/sessions`. Only the fields the app reads; every one beyond `id`
/// and `status` is optional, so a field the server drops later degrades a row, not the list.
/// The JSON objects whose inner shape Zimmer does not promise (`config`, `metadata`,
/// `custom_metadata`, `effort`) are read through types that never throw: a key that changes
/// type on the server blanks that one field rather than the whole list.
public struct SessionSummary: Hashable, Sendable, Codable, Identifiable {
    public let id: Int
    public var slug: String?
    public var title: String?
    public var status: SessionStatus
    public var agentRuntime: String?
    public var prompt: String?
    public var createdAt: Date?
    public var updatedAt: Date?
    /// When the agent or Zimmer last changed the session — new transcript output or tool
    /// calls, a turn starting or ending, a failure (`Session#last_changed_at`). A person
    /// opening or reading it does not move it. Nil from a server that predates it.
    public var lastChangedAt: Date?
    public var archivedAt: Date?
    /// When a trashed session's clone and attachments are deleted for good.
    public var trashAfter: Date?
    public var goal: String?
    public var notes: String?
    /// The stored board-visibility choice: `visible`, `hidden`, `snoozed` or `backlogged`.
    public var visibility: SessionVisibility?
    /// That choice with an expired snooze already resolved back to visible — what a board draws.
    public var effectiveVisibility: SessionVisibility?
    public var snoozedUntil: Date?
    /// The Your board category a person put the session in (`BoardCategory.id`), or nil for
    /// Uncategorized. Presentation only, like visibility.
    public var boardCategoryID: Int?
    /// The stored CarPlay-fit mark, `carplay_ok` or `laptop_only` (see `CarplayFit`), current
    /// or stale. Raw, so a value from a later server decodes rather than failing the row.
    public var carplayFit: String?
    /// That mark while it is current, nil once the session has moved past it — what a board
    /// filtering for a driver reads.
    public var effectiveCarplayFit: String?
    public var carplayFitReason: String?
    /// Who wrote the mark: `auto`, `human`, `assistant` or `session`.
    public var carplayFitSource: String?
    public var carplayFitSetAt: Date?
    /// The transcript position the mark was written against.
    public var carplayFitLineCount: Int?
    /// The server's line for it: "Laptop only (a credential) · auto · current".
    public var carplayFitSummary: String?
    /// `priority` or `spot`: the class the session actually runs under.
    public var priorityClass: String?
    /// The class chosen for this one session, or nil when its genesis decides — the web
    /// page's *Derive it*. `priorityClass` is the answer either way.
    public var schedulingClass: String?
    /// Where the session came from, a `SessionGenesis` key (`web_ui`, `slack`, …).
    public var genesis: String?
    public var heartbeatEnabled: Bool?
    /// How often the heartbeat nudges a session waiting for input, in seconds.
    public var heartbeatIntervalSeconds: Int?
    /// The agent runtime's own session id, stamped once the spawn pipeline has a clone and
    /// before the runtime launches. Blank on a session whose agent never launched.
    public var runtimeSessionID: String?
    public var precedence: Int?
    /// Claude Code's context-compaction threshold in tokens (`CLAUDE_CODE_AUTO_COMPACT_WINDOW`),
    /// a per-session override of the column default; only a Claude Code session honours it.
    public var autoCompactWindow: Int?
    public var effort: EffortSummary?
    public var config: SessionConfig?
    public var metadata: SessionMetadata?
    public var customMetadata: SessionCustomMetadata?
    /// The catalog artifacts chosen for this session (not the plugin-bundled or injected ones).
    public var mcpServers: [String]?
    public var catalogSkills: [String]?
    public var catalogHooks: [String]?
    public var catalogPlugins: [String]?
    /// Every MCP server the session has wired: the chosen ones, the ones its plugins bring,
    /// and the ones Zimmer injects. What the web UI draws a connection chip for.
    public var allMcpServers: [String]?
    /// The injected subset alone (the self-session server, say): drawn dashed on the web.
    public var injectedMcpServers: [String]?
    /// What the dashboard's row shows that the session object does not carry, when the list
    /// was read with `include=board_row`; Ranked and search read the agent root from it. Nil when it was not read, which
    /// is not the same as a session with no summary. Not part of `session`.
    public var boardRow: BoardRow? = nil

    enum CodingKeys: String, CodingKey {
        case id, slug, title, status, prompt, goal, visibility, precedence, effort, config, metadata, genesis
        case agentRuntime = "agent_runtime"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case lastChangedAt = "last_changed_at"
        case archivedAt = "archived_at"
        case trashAfter = "trash_after"
        case notes = "session_notes"
        case effectiveVisibility = "effective_visibility"
        case snoozedUntil = "snoozed_until"
        case boardCategoryID = "board_category_id"
        case carplayFit = "carplay_fit"
        case effectiveCarplayFit = "effective_carplay_fit"
        case carplayFitReason = "carplay_fit_reason"
        case carplayFitSource = "carplay_fit_source"
        case carplayFitSetAt = "carplay_fit_set_at"
        case carplayFitLineCount = "carplay_fit_line_count"
        case carplayFitSummary = "carplay_fit_summary"
        case priorityClass = "priority_class"
        case schedulingClass = "scheduling_class"
        case heartbeatEnabled = "heartbeat_enabled"
        case heartbeatIntervalSeconds = "heartbeat_interval_seconds"
        case runtimeSessionID = "session_id"
        case autoCompactWindow = "auto_compact_window"
        case customMetadata = "custom_metadata"
        case mcpServers = "mcp_servers"
        case catalogSkills = "catalog_skills"
        case catalogHooks = "catalog_hooks"
        case catalogPlugins = "catalog_plugins"
        case allMcpServers = "all_mcp_servers"
        case injectedMcpServers = "injected_mcp_servers"
    }

    public init(
        id: Int, slug: String? = nil, title: String? = nil, status: SessionStatus,
        agentRuntime: String? = nil, prompt: String? = nil,
        createdAt: Date? = nil, updatedAt: Date? = nil, archivedAt: Date? = nil,
        goal: String? = nil, notes: String? = nil,
        visibility: SessionVisibility? = nil, snoozedUntil: Date? = nil,
        priorityClass: String? = nil, precedence: Int? = nil, effort: EffortSummary? = nil, model: String? = nil,
        agentRoot: String? = nil, lastUserActivityAt: Date? = nil, pullRequests: [PullRequestLink] = [],
        genesis: String? = nil, autoCompactWindow: Int? = nil, boardCategoryID: Int? = nil,
        lastChangedAt: Date? = nil
    ) {
        self.id = id
        self.slug = slug
        self.title = title
        self.status = status
        self.agentRuntime = agentRuntime
        self.prompt = prompt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastChangedAt = lastChangedAt
        self.archivedAt = archivedAt
        self.goal = goal
        self.notes = notes
        self.visibility = visibility
        self.effectiveVisibility = visibility
        self.snoozedUntil = snoozedUntil
        self.priorityClass = priorityClass
        self.genesis = genesis
        self.precedence = precedence
        self.autoCompactWindow = autoCompactWindow
        self.boardCategoryID = boardCategoryID
        self.effort = effort
        self.config = model.map { SessionConfig(model: $0) }
        self.metadata = (agentRoot != nil || lastUserActivityAt != nil)
            ? SessionMetadata(agentRoot: agentRoot, lastUserActivityAt: lastUserActivityAt) : nil
        self.customMetadata = pullRequests.isEmpty ? nil : SessionCustomMetadata(pullRequests: pullRequests)
    }

    /// The title, or what Zimmer's web UI falls back to.
    public var displayTitle: String {
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return title }
        return "Session \(id)"
    }

    public var isPriority: Bool { priorityClass == "priority" }
    /// The class is the genesis's, not one chosen for this session.
    public var schedulingClassDerived: Bool { (schedulingClass ?? "").isEmpty }
    public var model: String? { config?.model }
    /// The agent root's catalog name: as recorded at creation, else as the server resolves it.
    public var agentRoot: String? { metadata?.agentRoot ?? boardRow?.agentRoot }
    /// When a person last did something to this session — the web UI's "Last Touched" key,
    /// which falls back to when the session was created.
    public var lastTouchedAt: Date? { metadata?.lastUserActivityAt ?? createdAt }
    /// When the agent or Zimmer last changed this session — the web UI's "Last Changed" key and
    /// Your board's order inside a category, which falls back to when the session was created.
    public var lastChangedOrCreatedAt: Date? { lastChangedAt ?? createdAt }
    public var pullRequests: [PullRequestLink] { customMetadata?.pullRequests ?? [] }

    /// The PR the web UI's Merge button is offered for: the newest one, open, with CI green
    /// (`Sessions::PrSummary#mergeable?`). Nothing else counts as green.
    public var mergeablePullRequest: PullRequestLink? {
        guard let latest = pullRequests.last, latest.state == "open", latest.ci == "pass" else { return nil }
        return latest
    }

    /// What the board shows for this session's visibility, with an expired snooze read as visible.
    public var boardVisibility: SessionVisibility { effectiveVisibility ?? visibility ?? .visible }

    /// The CarPlay-fit mark in force: nil when there is none, when it is stale, or when it is
    /// a value this build does not know.
    public var currentCarplayFit: CarplayFit? { effectiveCarplayFit.flatMap(CarplayFit.init(rawValue:)) }
    /// Why, when the mark in force says.
    public var currentCarplayFitReason: CarplayFitReason? {
        currentCarplayFit == nil ? nil : carplayFitReason.flatMap(CarplayFitReason.init(rawValue:))
    }

    public var hasNotes: Bool {
        !(notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Each wired MCP server and how its connection stands, in the web UI's order: the
    /// effective set, read against `custom_metadata.mcp_servers_status`. A server with no
    /// entry is pending, as the web chip reads it.
    public var mcpConnections: [McpConnection] {
        let names = allMcpServers ?? mcpServers ?? []
        let injected = Set(injectedMcpServers ?? [])
        // In the effective set, neither chosen nor injected: a plugin brought it.
        let chosen = Set(mcpServers ?? [])
        let statuses = customMetadata?.mcpServerStatuses ?? [:]
        var seen = Set<String>()
        return names.compactMap { name in
            guard seen.insert(name).inserted else { return nil }
            let status = statuses[name]
            let isInjected = injected.contains(name)
            return McpConnection(name: name, state: McpConnection.State(status?.status), error: status?.error, injected: isInjected,
                                 fromPlugin: allMcpServers != nil && !isInjected && !chosen.contains(name))
        }
    }
}

/// One MCP server on a session and whether its agent reached it — the web UI's MCP chips:
/// green for connected, red for failed (with the error a tap away), grey while pending.
public struct McpConnection: Hashable, Sendable, Identifiable {
    public enum State: String, Hashable, Sendable {
        case connected, failed, pending

        /// Anything but connected or failed reads as pending, as the web chip reads it.
        public init(_ raw: String?) {
            self = raw.flatMap(State.init(rawValue:)) ?? .pending
        }

        public var label: String {
            switch self {
            case .connected: return "Connected"
            case .failed: return "Failed"
            case .pending: return "Pending connection"
            }
        }
    }

    public var name: String
    public var state: State
    public var error: String?
    /// Zimmer added it rather than anyone choosing it.
    public var injected: Bool
    /// One of the session's plugins brought it: it is not in the session's own list, so the
    /// editor cannot remove it, as the web UI's read-only plugin chip says.
    public var fromPlugin: Bool

    public var id: String { name }

    public init(name: String, state: State, error: String? = nil, injected: Bool = false, fromPlugin: Bool = false) {
        self.name = name
        self.state = state
        self.error = error
        self.injected = injected
        self.fromPlugin = fromPlugin
    }
}

/// One entry of `custom_metadata.mcp_servers_status`, as the MCP log poller writes it.
public struct McpServerStatus: Hashable, Sendable, Codable {
    public var status: String?
    public var error: String?

    public init(status: String?, error: String? = nil) {
        self.status = status
        self.error = error
    }

    enum CodingKeys: String, CodingKey { case status, error }

    public init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        status = try? container?.decodeIfPresent(String.self, forKey: .status)
        error = try? container?.decodeIfPresent(String.self, forKey: .error)
    }
}

/// Board visibility: how a person tidies their board. It never starts, stops or reorders a
/// session — that is `status`. A snoozed session comes back on its own when the time passes.
public enum SessionVisibility: String, Hashable, Sendable, Codable {
    case visible, hidden, snoozed, backlogged

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = SessionVisibility(rawValue: raw) ?? .visible
    }
}

/// `effort` on a session: the level in force, whether it was chosen, and the levels the
/// session's model accepts — so the picker needs no model catalog of its own.
public struct EffortSummary: Hashable, Sendable, Codable {
    public var level: String?
    public var source: String?
    public var `default`: String?
    public var levels: [String]

    public init(level: String?, source: String? = nil, default defaultLevel: String? = nil, levels: [String] = []) {
        self.level = level
        self.source = source
        self.default = defaultLevel
        self.levels = levels
    }

    enum CodingKeys: String, CodingKey { case level, source, `default`, levels }

    public init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        level = try? container?.decodeIfPresent(String.self, forKey: .level)
        source = try? container?.decodeIfPresent(String.self, forKey: .source)
        self.default = try? container?.decodeIfPresent(String.self, forKey: .default)
        levels = (try? container?.decodeIfPresent([String].self, forKey: .levels)) ?? []
    }

    public var isExplicit: Bool { source == "explicit" }
}

/// The part of a session's free-form `config` the app reads.
public struct SessionConfig: Hashable, Sendable, Codable {
    public var model: String?

    public init(model: String?) { self.model = model }

    enum CodingKeys: String, CodingKey { case model }

    public init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        model = try? container?.decodeIfPresent(String.self, forKey: .model)
    }
}

/// The part of a session's Zimmer-owned `metadata` the app reads.
public struct SessionMetadata: Hashable, Sendable, Codable {
    public var agentRoot: String?
    public var lastUserActivityAt: Date?
    /// Why a session failed, as the web UI's failure details read it: the reason the state
    /// machine recorded, the exception and its class, and the process's exit status.
    public var failureReason: String?
    /// Where the session's clone is, once it has one.
    public var clonePath: String?
    public var exceptionMessage: String?
    public var exceptionClass: String?
    public var exitStatus: Int?

    public init(agentRoot: String?, lastUserActivityAt: Date? = nil,
                failureReason: String? = nil, exceptionMessage: String? = nil, exceptionClass: String? = nil, exitStatus: Int? = nil) {
        self.agentRoot = agentRoot
        self.lastUserActivityAt = lastUserActivityAt
        self.failureReason = failureReason
        self.exceptionMessage = exceptionMessage
        self.exceptionClass = exceptionClass
        self.exitStatus = exitStatus
    }

    enum CodingKeys: String, CodingKey {
        case agentRoot = "agent_root_key"
        case lastUserActivityAt = "last_user_activity_at"
        case failureReason = "failure_reason"
        case clonePath = "clone_path"
        case exceptionMessage = "exception_message"
        case exceptionClass = "exception_class"
        case exitStatus = "exit_status"
    }

    public init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        agentRoot = try? container?.decodeIfPresent(String.self, forKey: .agentRoot)
        // A string the server writes by hand, so a value that is not a timestamp is ignored,
        // as the web UI's `LAST_TOUCHED_ORDER` ignores it.
        lastUserActivityAt = (try? container?.decodeIfPresent(String.self, forKey: .lastUserActivityAt)).flatMap(ZimmerJSON.parseDate)
        failureReason = try? container?.decodeIfPresent(String.self, forKey: .failureReason)
        clonePath = try? container?.decodeIfPresent(String.self, forKey: .clonePath)
        exceptionMessage = try? container?.decodeIfPresent(String.self, forKey: .exceptionMessage)
        exceptionClass = try? container?.decodeIfPresent(String.self, forKey: .exceptionClass)
        // Written as a number or as a string, depending on who recorded it.
        if let status = try? container?.decodeIfPresent(Int.self, forKey: .exitStatus) {
            exitStatus = status
        } else {
            exitStatus = (try? container?.decodeIfPresent(String.self, forKey: .exitStatus)).flatMap(Int.init)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(agentRoot, forKey: .agentRoot)
        try container.encodeIfPresent(lastUserActivityAt.map { ISO8601DateFormatter().string(from: $0) }, forKey: .lastUserActivityAt)
        try container.encodeIfPresent(failureReason, forKey: .failureReason)
        try container.encodeIfPresent(clonePath, forKey: .clonePath)
        try container.encodeIfPresent(exceptionMessage, forKey: .exceptionMessage)
        try container.encodeIfPresent(exceptionClass, forKey: .exceptionClass)
        try container.encodeIfPresent(exitStatus, forKey: .exitStatus)
    }

    /// The web UI shows failure details only when there is a reason recorded.
    public var hasFailureDetails: Bool { !(failureReason ?? "").isEmpty }
}

/// A pull request a session opened, as Zimmer's PR poller records it.
public struct PullRequestLink: Hashable, Sendable, Identifiable {
    public var url: URL
    /// `open`, `merged`, `closed`, or nil before the poller has looked.
    public var state: String?
    /// The CI rollup on an open PR, as `Github::PrStatusEvaluator` writes it: `pass`, `fail`,
    /// `pending`, `skipping` or `cancel`.
    public var ci: String?

    public var id: URL { url }

    public init(url: URL, state: String? = nil, ci: String? = nil) {
        self.url = url
        self.state = state
        self.ci = ci
    }

    /// `#1261`, read from the URL; the web UI's label for the same link.
    public var label: String {
        let parts = url.path.split(separator: "/")
        if let index = parts.firstIndex(of: "pull"), parts.indices.contains(index + 1) { return "#\(parts[index + 1])" }
        return "PR"
    }
}

/// The part of a session's `custom_metadata` the app reads: its pull requests, newest last,
/// and how each MCP server's connection stands.
public struct SessionCustomMetadata: Hashable, Sendable, Codable {
    public var pullRequests: [PullRequestLink]
    public var mcpServerStatuses: [String: McpServerStatus]

    public init(pullRequests: [PullRequestLink], mcpServerStatuses: [String: McpServerStatus] = [:]) {
        self.pullRequests = pullRequests
        self.mcpServerStatuses = mcpServerStatuses
    }

    enum CodingKeys: String, CodingKey {
        case urls = "github_pull_request_urls"
        case statuses = "github_pull_request_statuses"
        case ci = "github_pull_request_ci_statuses"
        case mcpServerStatuses = "mcp_servers_status"
    }

    public init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        let urls = (try? container?.decodeIfPresent([String].self, forKey: .urls)) ?? []
        let statuses = (try? container?.decodeIfPresent([String: String].self, forKey: .statuses)) ?? [:]
        let ci = (try? container?.decodeIfPresent([String: String].self, forKey: .ci)) ?? [:]
        pullRequests = urls.compactMap { raw in
            guard let url = URL(string: raw), url.scheme == "https" else { return nil }
            return PullRequestLink(url: url, state: statuses[raw], ci: ci[raw])
        }
        mcpServerStatuses = (try? container?.decodeIfPresent([String: McpServerStatus].self, forKey: .mcpServerStatuses)) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(pullRequests.map(\.url.absoluteString), forKey: .urls)
        try container.encode(Dictionary(pullRequests.compactMap { pr in pr.state.map { (pr.url.absoluteString, $0) } }, uniquingKeysWith: { a, _ in a }), forKey: .statuses)
        try container.encode(Dictionary(pullRequests.compactMap { pr in pr.ci.map { (pr.url.absoluteString, $0) } }, uniquingKeysWith: { a, _ in a }), forKey: .ci)
        if !mcpServerStatuses.isEmpty { try container.encode(mcpServerStatuses, forKey: .mcpServerStatuses) }
    }
}

struct SessionListResponse: Decodable {
    struct Pagination: Decodable { let total_pages: Int? }
    let sessions: [SessionSummary]
    let pagination: Pagination?
    /// `view=user` / `view=ranked`: more matched than the one page holds.
    let truncated: Bool?
    /// `include=board_row`, keyed by session id.
    let board_rows: [String: BoardRow]?
    /// `view=board_v2`: every category, in board order.
    let board_categories: [BoardCategory]?

    /// The sessions, each with its board row when the server sent one.
    var rows: [SessionSummary] { BoardRow.attach(board_rows, to: sessions) }
}

/// What a dashboard row shows that `session` does not carry (`include=board_row`).
public struct BoardRow: Hashable, Sendable, Codable {
    public var agentRoot: String?
    public var statusSummary: StatusSummary?

    public init(agentRoot: String? = nil, statusSummary: StatusSummary? = nil) {
        self.agentRoot = agentRoot
        self.statusSummary = statusSummary
    }

    /// Each session with its row, by id, when the server sent rows.
    static func attach(_ rows: [String: BoardRow]?, to sessions: [SessionSummary]) -> [SessionSummary] {
        guard let rows else { return sessions }
        return sessions.map { session in
            var session = session
            session.boardRow = rows[String(session.id)]
            return session
        }
    }

    enum CodingKeys: String, CodingKey {
        case agentRoot = "agent_root"
        case statusSummary = "status_summary"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agentRoot = try? container.decodeIfPresent(String.self, forKey: .agentRoot)
        statusSummary = try? container.decodeIfPresent(StatusSummary.self, forKey: .statusSummary)
    }
}

/// How current a row's status summary is, as the dashboard's chip says it.
public enum SummaryFreshness: Hashable, Sendable {
    /// A new one is being written.
    case regenerating
    /// Messages landed after it was written: it describes an earlier point.
    case stale(messages: Int)
    case current

    public init(_ summary: StatusSummary) {
        if summary.generating == true {
            self = .regenerating
        } else if let behind = summary.messagesSinceGenerated, behind > 0 {
            self = .stale(messages: behind)
        } else {
            self = .current
        }
    }

    public var label: String {
        switch self {
        case .regenerating: return "Regenerating"
        case .stale: return "Stale"
        case .current: return "Up to date"
        }
    }
}
