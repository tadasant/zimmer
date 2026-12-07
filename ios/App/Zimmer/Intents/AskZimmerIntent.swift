import AppIntents
import Foundation
import ZimmerKit

/// *Ask Zimmer*: start a Quick Router session from words a Shortcut hands over, without opening
/// the app — the Action Button's dictate-then-send. The rules (the blank check, the start, every
/// failure's sentence) are `AskZimmer` in ZimmerKit; this is the wiring.
///
/// It uses the app's own sign-in and edge credential, and cannot renew the edge one without Zimmer
/// on screen: when they have lapsed it fails with `AskZimmerFailure.signInMessage`, whose fix is to
/// open the app and sign in.
struct StartQuickRouterIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask Zimmer"
    static var description: IntentDescription {
        IntentDescription("Starts a Quick Router session in Zimmer with your request, and returns the new session.")
    }
    static let openAppWhenRun = false
    /// Never from a locked phone without Face ID, Touch ID or the passcode. The app's tokens are
    /// readable while it is locked (`AfterFirstUnlockThisDeviceOnly`), and the server records the
    /// words as its owner's own message, so without this anyone speaking to a locked phone could
    /// start a session as them. Unlocked, as on the Action Button in hand, nothing is asked.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    /// Optional, so an empty dictation reaches `perform` and fails with `.emptyPrompt` rather than
    /// Shortcuts stopping to ask for a value in the middle of a background run.
    @Parameter(title: "Request", inputOptions: String.IntentInputOptions(multiline: true))
    var prompt: String?

    @Parameter(title: "Spoken", description: "The request was dictated, so the agent allows for transcription slips.",
               default: false)
    var spoken: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Ask Zimmer \(\.$prompt)") {
            \.$spoken
        }
    }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<StartedZimmerSession> & ProvidesDialog {
        do {
            let connection = AppEnvironment.shared.backgroundConnection()
            let started = try await AskZimmer.start(prompt, api: connection?.api, web: connection?.web, spoken: spoken)
            let session = StartedZimmerSession(started)
            return .result(value: session, dialog: "Started Zimmer session #\(started.sessionID).")
        } catch {
            throw AskZimmerIntentError(AskZimmerFailure(error))
        }
    }
}

/// The failure as Shortcuts shows it: `localizedStringResource` is the text in the alert and in
/// the shortcut's run log.
struct AskZimmerIntentError: Error, CustomLocalizedStringResourceConvertible, LocalizedError {
    let failure: AskZimmerFailure

    init(_ failure: AskZimmerFailure) {
        self.failure = failure
    }

    var localizedStringResource: LocalizedStringResource { "\(failure.message)" }
    var errorDescription: String? { failure.message }
}

/// What *Ask Zimmer* returns: the new session's id and link, each usable on its own in a
/// Shortcut (a notification's body, an *Open URLs* action).
struct StartedZimmerSession: TransientAppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Zimmer Session" }

    @Property(title: "Session ID")
    var sessionID: Int

    @Property(title: "URL")
    var url: URL?

    init() {
        sessionID = 0
        url = nil
    }

    init(_ started: QuickRouterStart) {
        sessionID = started.sessionID
        url = started.sessionURL
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "Zimmer session #\(sessionID)", subtitle: "\(url?.absoluteString ?? "")")
    }
}

/// *Ask Zimmer* in Shortcuts' app list and to Siri, with no setup.
struct ZimmerShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartQuickRouterIntent(),
            phrases: [
                "Ask \(.applicationName)",
                "Start a \(.applicationName) session",
            ],
            shortTitle: "Ask Zimmer",
            systemImageName: "bubble.left.and.text.bubble.right"
        )
    }
}
