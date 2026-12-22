import XCTest
@testable import ZimmerKit

final class CloudflareAccessCredentialTests: XCTestCase {
    private let goodJWT = Fixtures.jwt(exp: Date().addingTimeInterval(30 * 86_400), issued: Date())

    private func credential(store: EdgeTokenStore, presenter: @escaping CloudflareAccessCredential.Presenter) -> CloudflareAccessCredential {
        CloudflareAccessCredential(apiBaseURL: Fixtures.appHost, store: store, presenter: presenter)
    }

    /// A presenter standing in for the sign-in sheet: answers with the callback Rails would
    /// redirect to, echoing the state from the handoff URL it was opened on.
    private func handoffPresenter(token: String, opened: OpenedURLs) -> CloudflareAccessCredential.Presenter {
        { url in
            opened.append(url)
            let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
            return URL(string: "com.tadasant.zimmer:/access/callback?state=\(state)#cf_access_token=\(token)")!
        }
    }

    func testTheHandoffOpensTheAppHostAndStoresTheTokenAfterCheckingState() async throws {
        let store = InMemoryEdgeTokenStore()
        let opened = OpenedURLs()
        let edge = credential(store: store, presenter: handoffPresenter(token: goodJWT, opened: opened))

        try await edge.login()

        let url = try XCTUnwrap(opened.urls.first)
        XCTAssertEqual(url.host, "zimmer-app.example.test")
        XCTAssertEqual(url.path, "/native/access-handoff")
        let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
        XCTAssertGreaterThanOrEqual(state.count, 32)
        XCTAssertEqual(store.load(), goodJWT)
        let headers = await edge.headers()
        XCTAssertEqual(headers, ["cf-access-token": goodJWT])
    }

    func testTheTokenIsReadFromTheFragmentAndTheStateFromTheQuery() throws {
        // The exact shape NativeAccessHandoffsController redirects to.
        let callback = URL(string: "com.tadasant.zimmer:/access/callback?state=mine#cf_access_token=\(goodJWT)")!
        XCTAssertEqual(try CloudflareAccessCredential.token(fromCallback: callback, state: "mine"), goodJWT)

        let otherState = URL(string: "com.tadasant.zimmer:/access/callback?state=other#cf_access_token=\(goodJWT)")!
        XCTAssertThrowsError(try CloudflareAccessCredential.token(fromCallback: otherState, state: "mine"))
        let tokenInQuery = URL(string: "com.tadasant.zimmer:/access/callback?state=mine&cf_access_token=\(goodJWT)")!
        XCTAssertThrowsError(try CloudflareAccessCredential.token(fromCallback: tokenInQuery, state: "mine"),
                             "the contract puts the token in the fragment; a query token is not accepted")
        let wrongPath = URL(string: "com.tadasant.zimmer:/oauth/callback?state=mine#cf_access_token=\(goodJWT)")!
        XCTAssertThrowsError(try CloudflareAccessCredential.token(fromCallback: wrongPath, state: "mine"))
        let noToken = URL(string: "com.tadasant.zimmer:/access/callback?state=mine")!
        XCTAssertThrowsError(try CloudflareAccessCredential.token(fromCallback: noToken, state: "mine"))
    }

    func testNoURLTheAppBuildsHasADoubleSlashInItsPath() {
        // The app host's tunnel answers 404 to any path containing `//`.
        let origins = [URL(string: "https://zimmer-app.example.test")!, URL(string: "https://zimmer-app.example.test/")!]
        for base in origins {
            let flow = OAuthSignIn(origins: ServerOrigins(web: base, api: base))
            let urls = [
                CloudflareAccessCredential.handoffURL(apiBaseURL: base, state: "s"),
                flow.authorizeURL,
                flow.tokenRequest(code: "c").url,
                OAuthSignIn.refreshRequest(baseURL: base, refreshToken: "r").url,
                OAuthSignIn.revokeRequest(baseURL: base, token: "t").url,
                HTTPEndpoint(method: "GET", path: "/api/v1/sessions").url(relativeTo: base)!,
            ]
            for url in urls {
                XCTAssertFalse(url.path.contains("//"), "\(url.absoluteString) has a // in its path")
            }
        }
    }

    /// A week ahead, not a day: the phone renews only when its own screen is in front, and one used
    /// from the car for days at a time let a day's window pass unseen (2026-11-26).
    func testRefreshOfAThirtyDayTokenIsDueWithinAWeekOfExpiry() async {
        func thirtyDay(left: TimeInterval) -> String {
            let exp = Date().addingTimeInterval(left)
            return Fixtures.jwt(exp: exp, issued: exp.addingTimeInterval(-30 * 86_400))
        }
        let refuse: CloudflareAccessCredential.Presenter = { _ in throw URLError(.cancelled) }
        let fresh = credential(store: InMemoryEdgeTokenStore(goodJWT), presenter: refuse)
        let eightDays = credential(store: InMemoryEdgeTokenStore(thirtyDay(left: 8 * 86_400)), presenter: refuse)
        let sixDays = credential(store: InMemoryEdgeTokenStore(thirtyDay(left: 6 * 86_400)), presenter: refuse)
        let expiring = credential(store: InMemoryEdgeTokenStore(thirtyDay(left: 3_600)), presenter: refuse)
        let lapsed = credential(store: InMemoryEdgeTokenStore(Fixtures.jwt(exp: Date().addingTimeInterval(-60))), presenter: refuse)
        let missing = credential(store: InMemoryEdgeTokenStore(), presenter: refuse)

        let results = await [fresh.needsLogin(), eightDays.needsLogin(), sixDays.needsLogin(), expiring.needsLogin(),
                             lapsed.needsLogin(), missing.needsLogin()]
        XCTAssertEqual(results, [false, false, true, true, true, true])
        XCTAssertEqual(CloudflareAccessCredential.expiry(of: goodJWT).map { Int($0.timeIntervalSinceNow / 86_400) }, 29)
        XCTAssertNil(CloudflareAccessCredential.expiry(of: "not-a-jwt"))
    }

    // MARK: - Renewal fits the token's own lifetime

    /// A stand-in for Access with a live browser session: the sheet completes with no login. While the
    /// token it last issued is unexpired it hands that same one back, as Cloudflare documents ("when the
    /// application token expires, Cloudflare will automatically issue a new application token").
    private final class FakeAccess: @unchecked Sendable {
        enum EarlyHandoff { case sameToken, newTokenSameExpiry, newToken }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        private let lock = NSLock()
        private let lifetime: TimeInterval
        private let sendsIssuedAt: Bool
        private let early: EarlyHandoff
        private var elapsed: TimeInterval = 0
        private var expiry: Date?
        private var token = ""
        private var opened = 0

        init(lifetime: TimeInterval, sendsIssuedAt: Bool = true, early: EarlyHandoff = .sameToken) {
            self.lifetime = lifetime
            self.sendsIssuedAt = sendsIssuedAt
            self.early = early
        }

        var now: Date { lock.withLock { start.addingTimeInterval(elapsed) } }
        var sheets: Int { lock.withLock { opened } }
        func advance(to elapsed: TimeInterval) { lock.withLock { self.elapsed = elapsed } }

        func present(_ url: URL) -> URL {
            lock.withLock {
                opened += 1
                let now = start.addingTimeInterval(elapsed)
                let live = expiry.flatMap { $0 > now ? $0 : nil }
                if live == nil || early != .sameToken {
                    let exp = early == .newToken ? now.addingTimeInterval(lifetime) : live ?? now.addingTimeInterval(lifetime)
                    expiry = exp
                    token = Fixtures.jwt(exp: exp, issued: sendsIssuedAt ? now : nil)
                }
                let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
                return URL(string: "com.tadasant.zimmer:/access/callback?state=\(state)#cf_access_token=\(token)")!
            }
        }
    }

    /// How many sheets had opened by each visit to the phone's screen, at these moments after the first
    /// sign-in. Each visit is a new credential over the same store, as after a relaunch or a switch of
    /// deployment.
    private func sheets(_ access: FakeAccess, visitsAt visits: [TimeInterval]) async throws -> [Int] {
        let store = InMemoryEdgeTokenStore()
        var counts: [Int] = []
        for visit in [0] + visits {
            access.advance(to: visit)
            let edge = CloudflareAccessCredential(apiBaseURL: Fixtures.appHost, store: store,
                                                  presenter: { access.present($0) }, now: { access.now })
            try await edge.refreshIfNeeded()
            counts.append(access.sheets)
        }
        return counts
    }

    private let hour: TimeInterval = 3_600
    private let day: TimeInterval = 86_400

    /// A 30-day session with under a week left, whose handoff brings back a token with the same expiry:
    /// one sheet, however many visits and relaunches follow, until that token has expired.
    func testARenewalThatGainsNothingIsNotAskedForAgainUntilExpiry() async throws {
        for early in [FakeAccess.EarlyHandoff.sameToken, .newTokenSameExpiry] {
            let first = 24 * day
            let opened = try await sheets(FakeAccess(lifetime: 30 * day, early: early),
                                          visitsAt: [first, first + 153, first + 249, first + 4_641, 26 * day, 29 * day, 29.9 * day,
                                                     30 * day + 60, 31 * day])
            XCTAssertEqual(opened, [1, 2, 2, 2, 2, 2, 2, 2, 3, 3], "\(early)")
        }
    }

    /// A 24-hour token would be inside a fixed week's window from the moment it was issued.
    func testAFreshShortLivedTokenDoesNotAskAgain() async throws {
        for lifetime in [hour / 4, hour, 24 * hour, 7 * day] {
            let opened = try await sheets(FakeAccess(lifetime: lifetime), visitsAt: [1, 60, lifetime / 2, lifetime * 0.7])
            XCTAssertEqual(opened, [1, 1, 1, 1, 1], "a token lasting \(lifetime) s")
        }
    }

    /// Near expiry the sheet opens once, not on every visit, even when Access hands back the same token;
    /// and once more when that token has expired, which gets a new one.
    func testAShortLivedTokenAsksOnceNearExpiryAndOnceWhenItHasExpired() async throws {
        let opened = try await sheets(FakeAccess(lifetime: 24 * hour),
                                      visitsAt: [17 * hour, 19 * hour, 20 * hour, 23 * hour, 25 * hour, 26 * hour, 40 * hour])
        XCTAssertEqual(opened, [1, 1, 2, 2, 2, 3, 3, 3])
    }

    /// An edge that issues a new token at every handoff is renewed ahead of expiry, never lapsing.
    func testAnEdgeThatRemintsIsRenewedBeforeExpiry() async throws {
        let opened = try await sheets(FakeAccess(lifetime: 24 * hour, early: .newToken),
                                      visitsAt: [12 * hour, 20 * hour, 21 * hour, 30 * hour, 39 * hour])
        XCTAssertEqual(opened, [1, 1, 2, 2, 2, 3])
    }

    /// A 30-day token keeps the week's early renewal.
    func testAThirtyDayTokenIsRenewedAWeekAhead() async throws {
        let reminted = try await sheets(FakeAccess(lifetime: 30 * day, early: .newToken), visitsAt: [day, 22.9 * day, 23.1 * day, 24 * day])
        XCTAssertEqual(reminted, [1, 1, 1, 2, 2])
    }

    /// With no `iat` there is no lifetime to fit a window to, so the token is used until it expires.
    func testATokenWithNoIssuedAtIsRenewedOnlyOnceExpired() async throws {
        for lifetime in [24 * hour, 30 * day] {
            let opened = try await sheets(FakeAccess(lifetime: lifetime, sendsIssuedAt: false),
                                          visitsAt: [1, lifetime * 0.9, lifetime - 60, lifetime + 60, lifetime + 120])
            XCTAssertEqual(opened, [1, 1, 1, 1, 2, 2], "a token lasting \(lifetime) s")
        }
    }

    func testAnAccessRefusalOfAnAPICallRunsTheHandoffAndRetriesOnce() async throws {
        let store = InMemoryEdgeTokenStore(Fixtures.jwt(exp: Date().addingTimeInterval(-60)))
        let opened = OpenedURLs()
        let edge = credential(store: store, presenter: handoffPresenter(token: goodJWT, opened: opened))
        let list = Fixtures.json(200, ["sessions": []])
        let transport = ScriptedTransport([{ _ in Fixtures.accessRedirect }, { [list] _ in list }])
        let auth = AuthSession(store: Fixtures.signedIn(origins: Fixtures.split), transport: transport, edge: edge)
        let client = ZimmerHTTPClient(auth: auth, transport: transport, edge: edge)

        _ = try await client.sessions(.needsInput)

        XCTAssertEqual(opened.urls.count, 1)
        XCTAssertEqual(transport.sent.map(\.url.host), ["zimmer-app.example.test", "zimmer-app.example.test"])
        XCTAssertEqual(transport.sent[1].headers["cf-access-token"], goodJWT)
        XCTAssertEqual(transport.sent[1].headers["Authorization"], "Bearer zmr_oat_old", "the edge's token never displaces Zimmer's")
    }

    func testAnEdgeThatStillRefusesAfterTheHandoffIsEdgeRefusedAndKeepsTheZimmerSignIn() async throws {
        let opened = OpenedURLs()
        let edge = credential(store: InMemoryEdgeTokenStore(goodJWT), presenter: handoffPresenter(token: goodJWT, opened: opened))
        let transport = ScriptedTransport([{ _ in Fixtures.accessRefusal }, { _ in Fixtures.accessRefusal }])
        let store = Fixtures.signedIn(origins: Fixtures.split)
        let client = ZimmerHTTPClient(auth: AuthSession(store: store, transport: transport, edge: edge), transport: transport, edge: edge)

        do {
            _ = try await client.sessions(.active)
            XCTFail("expected edgeRefused")
        } catch {
            XCTAssertEqual(error as? ZimmerError, .edgeRefused)
        }
        XCTAssertEqual(opened.urls.count, 1, "one handoff, one retry, then stop")
        XCTAssertNotNil(store.load())
    }

    /// The 2026-11-26 CarPlay incident, end to end in ZimmerKit: the edge credential has lapsed, the
    /// car's tap asks Zimmer for its conversation, Access redirects to its login, and the sign-in sheet
    /// cannot open (the app's presenter refuses with no phone screen in front). The tap fails as the
    /// edge refusing the phone, which the car shows as a block to sign in on the phone rather than
    /// retrying the same refusal until it says Live Mode is unavailable.
    func testALapsedEdgeCredentialFromTheCarIsABlockToSignInOnThePhone() async throws {
        let opened = OpenedURLs()
        let noScreen: CloudflareAccessCredential.Presenter = { url in
            opened.append(url)
            throw ZimmerError.signIn("The sign-in sheet needs Zimmer open on the phone.")
        }
        let edge = credential(store: InMemoryEdgeTokenStore(Fixtures.jwt(exp: Date().addingTimeInterval(-60))), presenter: noScreen)
        let transport = ScriptedTransport([{ _ in Fixtures.accessRedirect }])
        let store = Fixtures.signedIn(origins: Fixtures.split)
        let client = ZimmerHTTPClient(auth: AuthSession(store: store, transport: transport, edge: edge), transport: transport, edge: edge)

        var thrown: Error?
        do {
            _ = try await client.live(from: .carplay).conversation(for: .startNew)
        } catch {
            thrown = error
        }

        let error = try XCTUnwrap(thrown, "the tap cannot have a conversation")
        XCTAssertEqual(error as? ZimmerError, .edgeRefused)
        XCTAssertEqual(transport.sent.count, 1, "nothing more is sent once the sheet cannot open")
        XCTAssertEqual(opened.urls.count, 1, "the renewal was tried, once")
        XCTAssertNotNil(store.load(), "Zimmer's own sign-in is kept")

        let block = try XCTUnwrap(LiveBlock(error: error))
        XCTAssertEqual(block, .signInOnPhone)
        var retry = LiveRetry()
        retry.asked()
        retry.gaveUp(blockedBy: block)
        XCTAssertNil(retry.failed(), "no retry is spent on a refusal every retry would meet")
        XCTAssertEqual(retry.tiles(callIsActive: false, conversationOpen: true), [.blocked(.signInOnPhone)])
        XCTAssertEqual(retry.tile(callIsActive: false).titleVariants.first, "Sign in on your phone")
    }

    /// The reminder to open the phone comes an hour into the renewal window, the same moment however
    /// often it is asked, and not at all once that moment has passed or with nothing to renew.
    func testTheRenewalReminderComesAnHourIntoTheWindow() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiry = now.addingTimeInterval(30 * 86_400)
        let token = Fixtures.jwt(exp: expiry, issued: now)
        let date = EdgeRenewalReminder.next(token: token, futileRenewal: nil, now: now)
        XCTAssertEqual(date, EdgeRenewalReminder(date: expiry.addingTimeInterval(-7 * 86_400 + 3_600), reason: .endsInAWeek))
        XCTAssertEqual(EdgeRenewalReminder.next(token: token, futileRenewal: nil, now: now.addingTimeInterval(86_400)), date, "the same moment, asked later")
        XCTAssertNil(EdgeRenewalReminder.next(token: token, futileRenewal: nil, now: expiry.addingTimeInterval(-6 * 86_400)), "inside the window, past the moment")
        XCTAssertNil(EdgeRenewalReminder.next(token: nil, futileRenewal: nil, now: now))
    }

    /// Once renewing early has gained nothing, opening Zimmer helps only after the expiry, so that is when
    /// the reminder comes.
    func testTheReminderComesAtTheExpiryOnceRenewingEarlyGainedNothing() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiry = now.addingTimeInterval(6 * 86_400)
        let token = Fixtures.jwt(exp: expiry, issued: expiry.addingTimeInterval(-30 * 86_400))
        XCTAssertEqual(EdgeRenewalReminder.next(token: token, futileRenewal: FutileRenewal(expiry: expiry, isLongLived: true), now: now),
                       EdgeRenewalReminder(date: expiry.addingTimeInterval(60), reason: .ended))
        XCTAssertNil(EdgeRenewalReminder.next(token: token, futileRenewal: FutileRenewal(expiry: expiry, isLongLived: true), now: expiry.addingTimeInterval(61)))
    }

    /// Access re-issues the token with the same expiry: the new one looks short-lived, and the reminder
    /// still comes. A second handoff that gains nothing changes neither the hold nor the reminder.
    func testAReissuedTokenWithTheSameExpiryKeepsTheHoldAndTheReminder() async throws {
        let access = FakeAccess(lifetime: 30 * day, early: .newTokenSameExpiry)
        let store = InMemoryEdgeTokenStore()
        let edge = CloudflareAccessCredential(apiBaseURL: Fixtures.appHost, store: store,
                                              presenter: { access.present($0) }, now: { access.now })
        try await edge.login()
        let expiry = access.start.addingTimeInterval(30 * day)
        for moment in [24 * day, 25 * day] {
            access.advance(to: moment)
            try await edge.login()
            let futile = await edge.futileRenewal()
            XCTAssertEqual(futile, FutileRenewal(expiry: expiry, isLongLived: true))
            XCTAssertEqual(EdgeRenewalReminder.next(token: store.load(), futileRenewal: futile, now: access.now),
                           EdgeRenewalReminder(date: expiry.addingTimeInterval(60), reason: .ended))
        }
        access.advance(to: 29.9 * day)
        let asksAgain = await edge.needsLogin()
        XCTAssertFalse(asksAgain)
    }

    /// A short session's hold does not bring a daily reminder with it.
    func testAShortLivedCredentialIsNotRemindedAboutOnceRenewingEarlyGainedNothing() async throws {
        let access = FakeAccess(lifetime: 24 * hour)
        let store = InMemoryEdgeTokenStore()
        let edge = CloudflareAccessCredential(apiBaseURL: Fixtures.appHost, store: store,
                                              presenter: { access.present($0) }, now: { access.now })
        try await edge.login()
        access.advance(to: 20 * hour)
        try await edge.login()
        let futile = await edge.futileRenewal()
        XCTAssertEqual(futile?.isLongLived, false)
        XCTAssertNil(EdgeRenewalReminder.next(token: store.load(), futileRenewal: futile, now: access.now))
    }

    /// A deployment with short sessions would otherwise be reminded every day or every few.
    func testAShortLivedCredentialIsNotRemindedAbout() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for days in [1.0, 7, 14] {
            XCTAssertNil(EdgeRenewalReminder.next(token: Fixtures.jwt(exp: now.addingTimeInterval(days * 86_400), issued: now), futileRenewal: nil, now: now))
        }
        XCTAssertNil(EdgeRenewalReminder.next(token: Fixtures.jwt(exp: now.addingTimeInterval(30 * 86_400)), futileRenewal: nil, now: now), "no iat")
    }

    /// Removing a deployment forgets the held-back renewal with the token.
    func testForgettingClearsTheTokenAndTheHeldBackRenewal() async throws {
        let store = InMemoryEdgeTokenStore()
        // Issued long ago and nearly over: the handoff brings back a token already due.
        let due = Fixtures.jwt(exp: Date().addingTimeInterval(3_600), issued: Date().addingTimeInterval(-23 * 3_600))
        let edge = credential(store: store, presenter: handoffPresenter(token: due, opened: OpenedURLs()))
        try await edge.login()
        XCTAssertNotNil(store.loadFutileRenewal())
        await edge.forget()
        XCTAssertNil(store.load())
        XCTAssertNil(store.loadFutileRenewal())
    }

    /// The hold is on asking ahead of expiry only: a refusal still opens the sheet at once.
    func testARefusalStillSignsInWhileARenewalIsHeldBack() async {
        let due = Fixtures.jwt(exp: Date().addingTimeInterval(3_600), issued: Date().addingTimeInterval(-23 * 3_600))
        let store = InMemoryEdgeTokenStore(due)
        store.saveFutileRenewal(CloudflareAccessCredential.expiry(of: due).map { FutileRenewal(expiry: $0, isLongLived: false) })
        let edge = credential(store: store, presenter: handoffPresenter(token: goodJWT, opened: OpenedURLs()))
        let heldBack = await edge.needsLogin()
        XCTAssertFalse(heldBack)
        let renewed = await edge.reauthenticate()
        XCTAssertTrue(renewed)
        XCTAssertEqual(store.load(), goodJWT)
        XCTAssertNil(store.loadFutileRenewal(), "a token that is not due ends the hold")
    }

    func testTheRedirectGuardStopsAtAccessLoginPagesOnly() {
        XCTAssertFalse(AccessRedirectGuard.shouldFollow(URL(string: "https://tadasant.cloudflareaccess.com/cdn-cgi/access/login/x")))
        XCTAssertTrue(AccessRedirectGuard.shouldFollow(URL(string: "https://zimmer-app.example.test/api/v1/sessions")))
    }
}

final class OpenedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [URL] = []
    func append(_ url: URL) { lock.withLock { stored.append(url) } }
    var urls: [URL] { lock.withLock { stored } }
}
