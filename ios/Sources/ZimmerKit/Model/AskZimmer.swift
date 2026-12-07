import Foundation

/// A Quick Router start the server has answered: the new session's id, and its web page.
public struct QuickRouterStart: Hashable, Sendable {
    public var sessionID: Int
    /// The server's own `session_url`; nil when it sent none.
    public var sessionURL: URL?

    public init(sessionID: Int, sessionURL: URL?) {
        self.sessionID = sessionID
        self.sessionURL = sessionURL
    }
}

/// The *Ask Zimmer* shortcut (`StartQuickRouterIntent` in the app): a Quick Router session
/// started from words a Shortcut hands over — typically a dictation — with no screen.
///
/// It runs with the app's own sign-in and edge credential, and nothing else. A Shortcut can
/// run it in the background long after the app was last opened, and the edge credential can
/// only be renewed from the app's own screen, so the likeliest failure is a lapsed sign-in.
/// Every way the sign-in can be refused therefore ends in one sentence whose fix is plain:
/// open Zimmer and sign in (`AskZimmerFailure.signInNeeded`).
public enum AskZimmer {
    /// The words, trimmed, or `.emptyPrompt` — before anything touches the network.
    public static func prompt(_ raw: String?) throws(AskZimmerFailure) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw .emptyPrompt }
        return trimmed
    }

    /// Start the session.
    ///
    /// - Parameters:
    ///   - api: the signed-in deployment's client, or nil when the app has none.
    ///   - web: that deployment's web origin, for the session's link when the server sent none.
    ///   - spoken: the words were dictated; the turn says `voice_dictation` so the agent can
    ///     allow for transcription slips.
    public static func start(_ raw: String?, api: ZimmerAPI?, web: URL?, spoken: Bool = false)
        async throws(AskZimmerFailure) -> QuickRouterStart {
        let words = try prompt(raw)
        guard let api else { throw .signInNeeded }
        do {
            var started = try await api.startQuickRouter(QuickRouterRequest(prompt: words),
                                                         modality: spoken ? .voiceDictation : nil)
            if started.sessionURL == nil, let web {
                started.sessionURL = ServerURL.join(web, "sessions/\(started.sessionID)")
            }
            return started
        } catch {
            throw Task.isCancelled ? .cancelled : AskZimmerFailure(error)
        }
    }
}

/// Why *Ask Zimmer* did not start a session, as one sentence Shortcuts shows.
///
/// Never an HTTP dump: the person reading it is holding a phone, often having just spoken,
/// and needs to know only whether to sign in, wait, or try again.
public enum AskZimmerFailure: Error, Equatable, Sendable, LocalizedError {
    /// Nothing to send: the dictation came back empty or blank.
    case emptyPrompt
    /// The app has never signed in, the Zimmer sign-in has ended, or the network edge in
    /// front of Zimmer refused the phone's edge credential. All are fixed by opening the app.
    case signInNeeded
    /// Zimmer's per-minute brake on new Quick Router sessions.
    case rateLimited
    /// The request never got an answer.
    case unreachable
    /// Zimmer, or the edge, gave up waiting.
    case timedOut
    /// Zimmer failed rather than refused.
    case serverError
    /// Zimmer refused this request for a reason of its own, in its own words when it gave them.
    case refused(String?)
    /// The run was stopped before Zimmer answered: the person stopped the shortcut, or the system
    /// ended it. The session may or may not have started.
    case cancelled
    /// An answer this build of the app cannot read, or a route the edge does not serve.
    case appOutOfDate

    public static let signInMessage =
        "Zimmer needs you to sign in again. Open the Zimmer app, sign in, then run this shortcut again."

    public init(_ error: Error) {
        if let failure = error as? AskZimmerFailure { self = failure; return }
        if error is CancellationError { self = .cancelled; return }
        guard let zimmer = error as? ZimmerError else {
            self = error is URLError ? .unreachable : .refused(nil)
            return
        }
        switch zimmer {
        case .notConfigured, .unauthorized, .edgeRefused, .edgeNeedsAppHost, .signIn:
            self = .signInNeeded
        // After a refresh, a 401 still means the app's token is not taken. A 403 is a sign-in
        // that may not act as the person (`require_the_app_to_act_as_a_person` elsewhere in the
        // API); quick_router does not refuse that way today, but signing in again is its fix.
        case .http(status: 401, _), .http(status: 403, _):
            self = .signInNeeded
        case .http(status: 429, _):
            self = .rateLimited
        case let .http(status, _) where status >= 500:
            self = .serverError
        case let .http(_, message):
            self = .refused(message)
        case .transport:
            self = .unreachable
        case .timedOut:
            self = .timedOut
        case .decoding, .edgeNotRouted:
            self = .appOutOfDate
        }
    }

    /// What Shortcuts shows.
    public var message: String {
        switch self {
        case .emptyPrompt:
            return "There was nothing to send to Zimmer. Say or type what you want, then run this shortcut again."
        case .signInNeeded:
            return Self.signInMessage
        case .rateLimited:
            return "Zimmer is limiting how many sessions start each minute. Wait a minute, then run this shortcut again."
        case .unreachable:
            return "Couldn't reach Zimmer. Check this phone's internet connection, then run this shortcut again."
        case .timedOut:
            return "Zimmer took too long to answer. Run this shortcut again in a moment."
        case .serverError:
            return "Zimmer had a problem starting the session. Run this shortcut again in a moment."
        case let .refused(reason?):
            let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !reason.isEmpty else { return Self.refused(nil).message }
            return "Zimmer didn't start a session: \(reason.prefix(200))"
        case .refused(nil):
            return "Zimmer didn't start a session. Open the Zimmer app to try it there."
        case .cancelled:
            return "The shortcut stopped before Zimmer answered. Check Zimmer for the session before running it again."
        case .appOutOfDate:
            return "Zimmer answered in a way this version of the app can't read. Update the Zimmer app, then run this shortcut again."
        }
    }

    public var errorDescription: String? { message }
}
