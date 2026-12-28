import XCTest
@testable import ZimmerKit

/// The *Ask Zimmer* shortcut: what it sends, what it hands back, and the one sentence every
/// failure becomes — above all, that every way the sign-in can be refused says to open the app
/// and sign in.
final class AskZimmerTests: XCTestCase {
    private static let signIn =
        "Zimmer needs you to sign in again. Open the Zimmer app, sign in, then run this shortcut again."

    /// The client the shortcut gets from `AppEnvironment.backgroundConnection()`: split origins
    /// behind Cloudflare Access, the app's stored edge JWT, and a presenter that can never show
    /// a sign-in sheet.
    private func client(_ handlers: [ScriptedTransport.Handler], tokens: InMemoryTokenStore = Fixtures.signedIn(origins: Fixtures.split),
                        edgeToken: String? = Fixtures.jwt(exp: Date().addingTimeInterval(20 * 86_400)))
        -> (ZimmerHTTPClient, ScriptedTransport) {
        let transport = ScriptedTransport(handlers)
        let edge = CloudflareAccessCredential(apiBaseURL: Fixtures.appHost, store: InMemoryEdgeTokenStore(edgeToken),
                                              presenter: { @Sendable _ in throw ZimmerError.edgeRefused })
        let auth = AuthSession(store: tokens, transport: transport, edge: edge)
        return (ZimmerHTTPClient(auth: auth, transport: transport, edge: edge, source: .app(version: "1.4.2")), transport)
    }

    private func failure(_ raw: String? = "Rotate the staging deploy key", api: ZimmerAPI?) async -> AskZimmerFailure? {
        do {
            _ = try await AskZimmer.start(raw, api: api, web: Fixtures.base)
            return nil
        } catch {
            return error
        }
    }

    // MARK: - Sending

    func testItSendsTheTrimmedWordsAndHandsBackTheSessionAndItsLink() async throws {
        let (api, transport) = client([{ _ in Fixtures.json(201, ["session_id": 4123, "session_url": "https://zimmer.example.test/sessions/4123"]) }])
        let started = try await AskZimmer.start("  Rotate the staging deploy key \n", api: api, web: Fixtures.base)
        XCTAssertEqual(started, QuickRouterStart(sessionID: 4123, sessionURL: URL(string: "https://zimmer.example.test/sessions/4123")))

        let sent = try XCTUnwrap(transport.sent.first)
        XCTAssertEqual(sent.url.absoluteString, "https://zimmer-app.example.test/api/v1/quick_router", "the app host, as every app call")
        XCTAssertEqual(sent.headers["Authorization"], "Bearer zmr_oat_old")
        XCTAssertNotNil(sent.headers["cf-access-token"], "the app's stored edge credential rides along")
        XCTAssertEqual(sent.headers["X-Zimmer-Client"], "ios/1.4.2")
        XCTAssertNil(sent.headers["X-Zimmer-Input-Modality"], "typed or unknown words claim no modality")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body ?? Data()) as? [String: Any])
        XCTAssertEqual(body as? [String: String], ["prompt": "Rotate the staging deploy key"])
    }

    func testSpokenWordsSayTheyWereDictated() async throws {
        let (api, transport) = client([{ _ in Fixtures.json(201, ["session_id": 4124]) }])
        _ = try await AskZimmer.start("rotate the staging deploy key", api: api, web: Fixtures.base, spoken: true)
        XCTAssertEqual(transport.sent.first?.headers["X-Zimmer-Input-Modality"], "voice_dictation")
        XCTAssertEqual(transport.sent.first?.headers["X-Zimmer-Client"], "ios/1.4.2")
    }

    func testWithNoLinkFromTheServerTheLinkIsTheWebOrigins() async throws {
        let (api, _) = client([{ _ in Fixtures.json(201, ["session_id": 4125]) }])
        let started = try await AskZimmer.start("x", api: api, web: Fixtures.base)
        XCTAssertEqual(started.sessionURL?.absoluteString, "https://zimmer.example.test/sessions/4125",
                       "the web origin a person opens, not the app host")
    }

    func testTheAppsOwnQuickRouterStillReadsJustTheID() async throws {
        let (api, transport) = client([{ _ in Fixtures.json(201, ["session_id": 4126, "session_url": "https://zimmer.example.test/sessions/4126"]) }])
        let id = try await api.startQuickRouter("x")
        XCTAssertEqual(id, 4126)
        XCTAssertNil(transport.sent.first?.headers["X-Zimmer-Input-Modality"])
    }

    func testTheFixtureStartsThroughTheDefaultAndLinksOnTheWebOrigin() async throws {
        let fake = FakeZimmerAPI()
        let started = try await AskZimmer.start("Rotate the staging deploy key", api: fake, web: Fixtures.base)
        XCTAssertEqual(started.sessionURL, ServerURL.join(Fixtures.base, "sessions/\(started.sessionID)"))
        let recorded = await fake.quickRouterRequests.last
        XCTAssertEqual(recorded?.prompt, "Rotate the staging deploy key")
    }

    // MARK: - Nothing to send

    func testABlankPromptFailsBeforeTheNetwork() async {
        for blank in [nil, "", "   ", "\n\t  \n"] as [String?] {
            let (api, transport) = client([])
            let failure = await failure(blank, api: api)
            XCTAssertEqual(failure, .emptyPrompt, "\(String(describing: blank))")
            XCTAssertTrue(transport.sent.isEmpty, "nothing is sent for \(String(describing: blank))")
        }
        XCTAssertEqual(AskZimmerFailure.emptyPrompt.message,
                       "There was nothing to send to Zimmer. Say or type what you want, then run this shortcut again.")
    }

    // MARK: - Every sign-in failure says: open the app and sign in

    func testTheAppNeverSignedIn() async {
        let failure = await failure(api: nil)
        XCTAssertEqual(failure, .signInNeeded)
        XCTAssertEqual(failure?.message, Self.signIn)
    }

    func testASignedOutAppWithAClientStillSaysSignIn() async {
        let (api, transport) = client([], tokens: InMemoryTokenStore())
        let failure = await failure(api: api)
        XCTAssertEqual(failure, .signInNeeded)
        XCTAssertTrue(transport.sent.isEmpty)
    }

    func testAnExpiredAccessCredentialRefusedByTheEdge() async {
        let (api, transport) = client([{ _ in Fixtures.accessRefusal }])
        let failure = await failure(api: api)
        XCTAssertEqual(failure, .signInNeeded)
        XCTAssertEqual(failure?.message, Self.signIn)
        XCTAssertEqual(transport.sent.count, 1, "no sign-in sheet behind a Shortcut, so no second try")
    }

    func testAMissingAccessCredentialRedirectedToTheAccessLogin() async {
        let (api, _) = client([{ _ in Fixtures.accessRedirect }], edgeToken: nil)
        let failure = await failure(api: api)
        XCTAssertEqual(failure, .signInNeeded)
    }

    func testAnEdgeRefusalOfTheTokenRefresh() async {
        let (api, _) = client([{ _ in Fixtures.accessRefusal }],
                              tokens: Fixtures.signedIn(expiresAt: Date().addingTimeInterval(-60), origins: Fixtures.split))
        let failure = await failure(api: api)
        XCTAssertEqual(failure, .signInNeeded)
    }

    func testARevokedOrExpiredZimmerSignIn() async {
        let (api, _) = client([
            { _ in Fixtures.json(401, ["error": "Unauthorized", "message": "Invalid token"]) },
            { _ in Fixtures.json(400, ["error": "invalid_grant"]) },
        ])
        let failure = await failure(api: api)
        XCTAssertEqual(failure, .signInNeeded)
        XCTAssertEqual(failure?.message, Self.signIn)
    }

    func testAnAppTokenRefusedEvenAfterARefresh() async {
        let (api, _) = client([
            { _ in Fixtures.json(401, ["error": "Unauthorized"]) },
            { _ in Fixtures.tokens() },
            { _ in Fixtures.json(401, ["error": "Unauthorized", "message": "Invalid token"]) },
        ])
        let failure = await failure(api: api)
        XCTAssertEqual(failure, .signInNeeded)
    }

    func testEveryEdgeAndSignInErrorMapsToSignIn() {
        let signInErrors: [ZimmerError] = [
            .notConfigured, .unauthorized, .edgeRefused, .edgeNeedsAppHost, .signIn("The edge sign-in came back without a usable token."),
            .http(status: 401, message: "Invalid token"), .http(status: 403, message: "Forbidden"),
        ]
        for error in signInErrors {
            XCTAssertEqual(AskZimmerFailure(error), .signInNeeded, "\(error)")
            XCTAssertEqual(AskZimmerFailure(error).message, Self.signIn, "\(error)")
        }
    }

    // MARK: - Everything else gets its own short sentence

    func testARateLimit() async {
        let (api, _) = client([{ _ in Fixtures.json(429, ["error": "Too Many Requests", "message": "at most 10 Quick Router sessions a minute from one address"]) }])
        let failure = await failure(api: api)
        XCTAssertEqual(failure, .rateLimited)
        XCTAssertEqual(failure?.message,
                       "Zimmer is limiting how many sessions start each minute. Wait a minute, then run this shortcut again.")
    }

    func testOffline() async {
        let (api, _) = client([{ _ in throw URLError(.notConnectedToInternet) }])
        let failure = await failure(api: api)
        XCTAssertEqual(failure, .unreachable)
        XCTAssertEqual(failure?.message,
                       "Couldn't reach Zimmer. Check this phone's internet connection, then run this shortcut again.")
    }

    func testAGatewayTimeout() async {
        let (api, _) = client([{ _ in HTTPResponse(statusCode: 524, headers: ["content-type": "text/html"], body: Data("<html>524</html>".utf8)) }])
        let failure = await failure(api: api)
        XCTAssertEqual(failure, .timedOut)
        XCTAssertEqual(failure?.message, "Zimmer took too long to answer. Run this shortcut again in a moment.")
    }

    func testAServerErrorIsNotAnHTTPDump() async {
        let (api, _) = client([{ _ in HTTPResponse(statusCode: 500, headers: ["content-type": "text/html", "x-request-id": "r1"],
                                                    body: Data("<html><body>We're sorry, but something went wrong.</body></html>".utf8)) }])
        let failure = await failure(api: api)
        XCTAssertEqual(failure, .serverError)
        XCTAssertEqual(failure?.message, "Zimmer had a problem starting the session. Run this shortcut again in a moment.")
        XCTAssertFalse(failure?.message.contains("500") ?? true)
    }

    func testARefusalInZimmersOwnWords() async {
        let (api, _) = client([{ _ in Fixtures.json(422, ["error": "Unprocessable Entity", "message": "prompt is too long (maximum 100,000 characters)"]) }])
        let failure = await failure(api: api)
        XCTAssertEqual(failure?.message, "Zimmer didn't start a session: prompt is too long (maximum 100,000 characters)")
        XCTAssertEqual(AskZimmerFailure.refused(nil).message, "Zimmer didn't start a session. Open the Zimmer app to try it there.")
        XCTAssertEqual(AskZimmerFailure.refused("  ").message, AskZimmerFailure.refused(nil).message)
    }

    func testAnAnswerThisBuildCannotRead() async {
        let (api, _) = client([{ _ in Fixtures.json(201, ["id": 1]) }])
        let failure = await failure(api: api)
        XCTAssertEqual(failure, .appOutOfDate)
        XCTAssertEqual(AskZimmerFailure(ZimmerError.edgeNotRouted("/api/v1/quick_router")), .appOutOfDate)
    }

    func testAStoppedRunSaysSoRatherThanBlamingTheNetwork() async {
        XCTAssertEqual(AskZimmerFailure(CancellationError()), .cancelled)
        let (api, _) = client([{ _ in throw URLError(.cancelled) }])
        let task = Task { () -> AskZimmerFailure? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await AskZimmer.start("x", api: api, web: Fixtures.base)
                return nil
            } catch let failure as AskZimmerFailure {
                return failure
            } catch {
                return nil
            }
        }
        let stopped = await task.value
        XCTAssertEqual(stopped, .cancelled)
        XCTAssertEqual(stopped?.message,
                       "The shortcut stopped before Zimmer answered. Check Zimmer for the session before running it again.")
    }

    func testASingleOriginRefusedByTheEdgeStillSaysSignIn() async {
        let transport = ScriptedTransport([{ _ in Fixtures.accessRefusal }])
        let auth = AuthSession(store: Fixtures.signedIn(), transport: transport)
        let api = ZimmerHTTPClient(auth: auth, transport: transport)
        let failure = await failure(api: api)
        XCTAssertEqual(failure, .signInNeeded, "edgeNeedsAppHost: opening the app shows what to fix")
    }

    // MARK: - Words that started no session are kept

    private func unsentAsks() -> UnsentAsks {
        let suite = "AskZimmerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return UnsentAsks(deployment: Deployment(id: "one", origins: Fixtures.split), defaults: defaults)
    }

    private func failure(keeping unsent: UnsentAsks, api: ZimmerAPI?, raw: String = " Rotate the key ",
                         patience: Duration = AskZimmer.patience) async -> AskZimmerFailure? {
        do {
            _ = try await AskZimmer.start(raw, api: api, web: Fixtures.base, unsent: unsent, patience: patience)
            return nil
        } catch {
            return error
        }
    }

    func testAFailedRunKeepsItsWordsAndWhy() async {
        let unsent = unsentAsks()
        let (api, _) = client([{ _ in throw URLError(.notConnectedToInternet) }])
        let failure = await failure(keeping: unsent, api: api)
        XCTAssertEqual(failure, .unreachable)
        XCTAssertEqual(unsent.toShow().map(\.words), ["Rotate the key"])
        XCTAssertEqual(unsent.toShow().first?.reason, AskZimmerFailure.unreachable.message)
        XCTAssertEqual(failure?.messageWithWordsKept.hasSuffix("Your request is saved in the Zimmer app."), true)
    }

    func testTheWordsAreKeptBeforeTheRequestGoesOutAndForgottenOnceItStarts() async {
        let unsent = unsentAsks()
        let later = Date().addingTimeInterval(UnsentAsks.inFlight + 60)
        let (api, _) = client([{ _ in
            // What a run iOS ends right here leaves behind.
            XCTAssertEqual(unsent.toShow(), [], "a run still going is not shown as unsent")
            XCTAssertEqual(unsent.toShow(now: later).map(\.words), ["Rotate the key"])
            XCTAssertEqual(unsent.toShow(now: later).first?.reason, AskZimmerFailure.cancelled.message)
            return Fixtures.json(201, ["session_id": 7])
        }])
        let failure = await failure(keeping: unsent, api: api)
        XCTAssertNil(failure)
        XCTAssertEqual(unsent.toShow(now: later), [])
    }

    func testABlankRequestKeepsNothing() async {
        let unsent = unsentAsks()
        let failure = await failure(keeping: unsent, api: nil, raw: " \n ")
        XCTAssertEqual(failure, .emptyPrompt)
        XCTAssertEqual(unsent.toShow(), [])
        XCTAssertEqual(failure?.messageWithWordsKept, failure?.message)
    }

    func testARunGivesUpBeforeIOSEndsItAndNothingIsSentAfterwards() async throws {
        XCTAssertLessThan(AskZimmer.patience, .seconds(25))
        let unsent = unsentAsks()
        // The token has expired, so the refresh is what the time goes on.
        let transport = LateTransport(delay: .milliseconds(500))
        let auth = AuthSession(store: Fixtures.signedIn(expiresAt: Date().addingTimeInterval(-60)), transport: transport)
        let api = ZimmerHTTPClient(auth: auth, transport: transport)
        let began = ContinuousClock.now
        let failure = await failure(keeping: unsent, api: api, patience: .milliseconds(50))
        XCTAssertLessThan(ContinuousClock.now - began, .milliseconds(450), "it does not wait for the refresh")
        XCTAssertEqual(failure, .noAnswer)

        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(transport.answered, ["/oauth/token"], "the start never goes out behind the person")
        XCTAssertEqual(unsent.toShow().first?.reason, AskZimmerFailure.noAnswer.message, "the first reason stands")
    }

    func testAStoppedRunAndASignedOutOneKeepTheirWords() async {
        let unsent = unsentAsks()
        let signedOut = await failure(keeping: unsent, api: nil)
        XCTAssertEqual(signedOut, .signInNeeded)
        XCTAssertEqual(unsent.toShow().first?.reason, Self.signIn)

        let (api, _) = client([{ _ in throw URLError(.cancelled) }])
        let run = Task { () -> AskZimmerFailure? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await AskZimmer.start("Stopped", api: api, web: Fixtures.base, unsent: unsent)
                return nil
            } catch {
                return error as? AskZimmerFailure
            }
        }
        let stopped = await run.value
        XCTAssertEqual(stopped, .cancelled)
        XCTAssertEqual(unsent.toShow().first?.words, "Stopped")
        XCTAssertEqual(unsent.toShow().first?.reason, AskZimmerFailure.cancelled.message)
    }

    func testUnsentWordsAreNewestFirstCappedAndGoWithTheDeployment() {
        let suite = "AskZimmerTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        for id in [Deployment.migratedID, "two"] {
            let deployment = Deployment(id: id, origins: Fixtures.split)
            let unsent = UnsentAsks(deployment: deployment, defaults: defaults)
            for n in 1...(UnsentAsks.limit + 1) { unsent.failed(unsent.keep("ask \(n)"), reason: "first") }
            let shown = unsent.toShow()
            XCTAssertEqual(shown.count, UnsentAsks.limit)
            XCTAssertEqual(shown.first?.words, "ask \(UnsentAsks.limit + 1)")
            unsent.failed(shown[0].id, reason: "second")
            XCTAssertEqual(unsent.toShow().first?.reason, "first")
            unsent.remove(shown[0].id)
            XCTAssertEqual(unsent.toShow().count, UnsentAsks.limit - 1)
            UserDefaultsDeploymentStore.forgetDefaults(of: deployment, in: defaults, legacyKeys: [])
            XCTAssertEqual(unsent.toShow(), [], id)
        }
    }

    func testShortcutsReadsTheSentenceAsTheErrorsDescription() {
        let cases: [AskZimmerFailure] = [.emptyPrompt, .signInNeeded, .rateLimited, .unreachable, .timedOut, .noAnswer, .serverError,
                                         .refused("nope"), .refused(nil), .cancelled, .appOutOfDate]
        for failure in cases {
            XCTAssertEqual((failure as Error).localizedDescription, failure.message, "\(failure)")
            XCTAssertFalse(failure.message.isEmpty)
        }
    }
}

/// Answers every request late, unless its task is cancelled first, as `URLSession` does.
private final class LateTransport: HTTPTransport, @unchecked Sendable {
    private let delay: Duration
    private let lock = NSLock()
    private var paths: [String] = []

    init(delay: Duration) { self.delay = delay }

    /// The paths it answered.
    var answered: [String] { lock.withLock { paths } }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await Task.sleep(for: delay)
        lock.withLock { paths.append(request.url.path) }
        return Fixtures.json(200, ["access_token": "new", "refresh_token": "next", "expires_in": 3600, "token_type": "Bearer", "session_id": 8])
    }
}
