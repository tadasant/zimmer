import Foundation

/// Words handed to *Ask Zimmer* that no session is known to have started from.
public struct UnsentAsk: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var words: String
    public var askedAt: Date
    /// Why it was not sent, in the shortcut's own sentence. Nil from the moment the words arrive
    /// until the run ends: a run iOS ends without warning leaves it nil.
    public var reason: String?

    public init(id: UUID = UUID(), words: String, askedAt: Date = Date(), reason: String? = nil) {
        self.id = id
        self.words = words
        self.askedAt = askedAt
        self.reason = reason
    }
}

/// The words of every *Ask Zimmer* run that did not start a session, kept on the phone until the
/// person sends or discards them, or `limit` newer ones have come.
///
/// Written before the request goes out, not when it fails: iOS can end a background run at any
/// moment, and then nothing after that moment runs. Kept per deployment under its `draft.` keys,
/// so signing out of a deployment forgets them with its other drafts.
public final class UnsentAsks: @unchecked Sendable {
    public static let key = "draft.askzimmer.unsent"
    /// The newest kept; a phone offline for a day must not grow this without end.
    static let limit = 20
    /// How long a run with no outcome is taken to be still going. Longer than iOS lets one last.
    static let inFlight: TimeInterval = 60

    /// One lock for every instance: the shortcut's and the screen's read and write the same key.
    private static let lock = NSLock()
    private let defaults: UserDefaults
    private let key: String

    public init(deployment: Deployment, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        key = deployment.defaultsKey(Self.key)
    }

    /// Keep `words` before they are sent.
    public func keep(_ words: String, now: Date = Date()) -> UUID {
        let ask = UnsentAsk(words: words, askedAt: now)
        update { $0 = Array(($0 + [ask]).suffix(Self.limit)) }
        return ask.id
    }

    /// Say why `id` was not sent. The first reason stands: what a request fails with after the
    /// run gave up on it is a consequence of that.
    public func failed(_ id: UUID, reason: String) {
        update { asks in
            guard let index = asks.firstIndex(where: { $0.id == id }), asks[index].reason == nil else { return }
            asks[index].reason = reason
        }
    }

    /// Forget `id`: its session started, or the person sent the words from the app or discarded them.
    public func remove(_ id: UUID) {
        update { $0.removeAll { $0.id == id } }
    }

    /// What to show the person, newest first. A run still going is left out; one that ended
    /// without an outcome was stopped, and says so.
    public func toShow(now: Date = Date()) -> [UnsentAsk] {
        Self.lock.withLock { load() }.reversed().compactMap { ask in
            if ask.reason != nil { return ask }
            guard now.timeIntervalSince(ask.askedAt) >= Self.inFlight else { return nil }
            var stopped = ask
            stopped.reason = AskZimmerFailure.cancelled.message
            return stopped
        }
    }

    private func update(_ change: (inout [UnsentAsk]) -> Void) {
        Self.lock.withLock {
            var asks = load()
            change(&asks)
            if asks.isEmpty {
                defaults.removeObject(forKey: key)
            } else {
                defaults.set(try? JSONEncoder().encode(asks), forKey: key)
            }
        }
    }

    private func load() -> [UnsentAsk] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([UnsentAsk].self, from: $0) } ?? []
    }
}
