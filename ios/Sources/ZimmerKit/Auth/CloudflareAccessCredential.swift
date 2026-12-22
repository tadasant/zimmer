import Foundation

/// A renewal that gained nothing: the handoff brought back a token that ends no later than the one before.
public struct FutileRenewal: Codable, Equatable, Sendable {
    /// When the token it left the phone with ends.
    public let expiry: Date
    /// Whether the session is long enough to remind about (`EdgeRenewalReminder`). Kept here because a
    /// token re-issued with the same expiry looks short-lived itself.
    public let isLongLived: Bool

    public init(expiry: Date, isLongLived: Bool) {
        self.expiry = expiry
        self.isLongLived = isLongLived
    }
}

/// Where the edge's JWT lives between launches. The app's is the Keychain.
public protocol EdgeTokenStore: Sendable {
    func load() -> String?
    func save(_ token: String?)
    /// The last renewal, if it gained nothing.
    func loadFutileRenewal() -> FutileRenewal?
    func saveFutileRenewal(_ renewal: FutileRenewal?)
}

public final class InMemoryEdgeTokenStore: EdgeTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    private var futileRenewal: FutileRenewal?
    public init(_ value: String? = nil) { self.value = value }
    public func load() -> String? { lock.withLock { value } }
    public func save(_ token: String?) { lock.withLock { value = token } }
    public func loadFutileRenewal() -> FutileRenewal? { lock.withLock { futileRenewal } }
    public func saveFutileRenewal(_ renewal: FutileRenewal?) { lock.withLock { futileRenewal = renewal } }
}

/// The edge login: the phone's own Cloudflare Access credential for the app host.
///
/// The app host sits behind an Access application that admits only the deployment's
/// Google policy. The phone earns a JWT by opening `GET /native/access-handoff` on that
/// host in the system sign-in sheet: Access runs its Google login, Rails checks the
/// assertion Access forwarded and redirects to
/// `com.tadasant.zimmer:/access/callback?state=…#cf_access_token=…`
/// (`NativeAccessHandoffsController`) — the JWT in the fragment, which no server or log
/// ever sees. The app checks `state` from the query, keeps the JWT in the Keychain, and
/// sends it as `cf-access-token` on every machine call.
///
/// The JWT lives as long as the deployment's Access session: 24 hours by Cloudflare's default, a
/// month at most. Re-running the handoff *is* the refresh: proactively when little of that life is
/// left (`renewalWindow`), and reactively when the edge refuses a request (`reauthenticate`). Both
/// need the sign-in sheet, so only the phone's own screen can renew it. The window is a week for a
/// 30-day JWT because a phone used from the car can go days without showing that screen, and a lapsed
/// credential refuses every call from the car before it reaches Zimmer. A shorter-lived JWT gets a
/// quarter of its life: a window longer than the life would make every new JWT due at once.
///
/// Access may answer an early handoff with the JWT the phone already holds, or one that ends no later:
/// it documents issuing a new one when the old one expires. Asking again would only open the sheet for
/// nothing on every visit, so once a renewal gains nothing the next waits until the JWT has expired or is
/// refused (`futileRenewal`). `EdgeRenewalReminder` then speaks at the expiry instead of ahead of it.
public actor CloudflareAccessCredential: EdgeCredential {
    public static let callbackScheme = "com.tadasant.zimmer"
    public static let callbackPath = "/access/callback"
    /// The longest renewal window, and the one a 30-day JWT gets.
    public static let refreshWindow: TimeInterval = 7 * 24 * 60 * 60
    /// The most of a JWT's life its renewal window may take.
    static let refreshFraction = 0.25

    /// Opens a URL in the system sign-in sheet and returns the callback it ended on.
    public typealias Presenter = @Sendable (URL) async throws -> URL

    private let apiBaseURL: URL
    private let store: EdgeTokenStore
    private let presenter: Presenter
    private let now: @Sendable () -> Date
    private var inFlight: Task<String, Error>?

    public init(
        apiBaseURL: URL,
        store: EdgeTokenStore,
        presenter: @escaping Presenter,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.apiBaseURL = apiBaseURL
        self.store = store
        self.presenter = presenter
        self.now = now
    }

    public func headers() async -> [String: String] {
        guard let token = store.load() else { return [:] }
        return ["cf-access-token": token]
    }

    public func reauthenticate() async -> Bool {
        (try? await login()) != nil
    }

    /// Whether the stored JWT is missing or expired, or inside its renewal window and not known to be one
    /// that renewing early does not move on.
    public func needsLogin() -> Bool {
        let now = now()
        guard let token = store.load(), let expiry = Self.expiry(of: token), expiry > now else { return true }
        return Self.isDue(token, now: now) && futileRenewal() == nil
    }

    /// The renewal that left the phone with the stored JWT, if it gained nothing.
    public func futileRenewal() -> FutileRenewal? {
        guard let renewal = store.loadFutileRenewal(),
              renewal.expiry == store.load().flatMap(Self.expiry(of:)) else { return nil }
        return renewal
    }

    /// How long before its expiry a JWT is due for renewal: a quarter of its life (`exp` − `iat`), a week
    /// at most. Zero without an `iat`: its life is unknown, and any guess could be longer than it.
    static func renewalWindow(of jwt: String) -> TimeInterval {
        guard let expiry = expiry(of: jwt), let issued = date("iat", in: jwt) else { return 0 }
        return min(refreshWindow, max(0, expiry.timeIntervalSince(issued)) * refreshFraction)
    }

    /// What to remember of a handoff that brought back `new`: nil when it moved the renewal on, which is a
    /// JWT that is not itself due and ends later than the one it replaces.
    private func futileRenewal(leaving new: String) -> FutileRenewal? {
        guard let expiry = Self.expiry(of: new) else { return nil }
        let old = store.load()
        let endsLater = old.flatMap(Self.expiry(of:)).map { expiry > $0 } ?? true
        if endsLater, !Self.isDue(new, now: now()) { return nil }
        let isLongLived = Self.isLongLived(new) || old.map(Self.isLongLived) == true || futileRenewal()?.isLongLived == true
        return FutileRenewal(expiry: expiry, isLongLived: isLongLived)
    }

    /// Whether a JWT gets the full week's window: one that lives 28 days or more.
    static func isLongLived(_ jwt: String) -> Bool {
        renewalWindow(of: jwt) == refreshWindow
    }

    private static func isDue(_ jwt: String, now: Date) -> Bool {
        guard let expiry = expiry(of: jwt) else { return true }
        return expiry.timeIntervalSince(now) <= renewalWindow(of: jwt)
    }

    /// Run the handoff if the stored JWT is missing or about to expire.
    public func refreshIfNeeded() async throws {
        if needsLogin() { _ = try await login() }
    }

    public func forget() {
        store.save(nil)
        store.saveFutileRenewal(nil)
    }

    /// Run the handoff once, however many callers ask at the same time.
    @discardableResult
    public func login() async throws -> String {
        if let inFlight { return try await inFlight.value }
        let state = PKCEPair.randomState()
        let url = Self.handoffURL(apiBaseURL: apiBaseURL, state: state)
        let presenter = self.presenter
        let task = Task { try Self.token(fromCallback: try await presenter(url), state: state) }
        inFlight = task
        defer { inFlight = nil }
        let token = try await task.value
        let futile = futileRenewal(leaving: token)
        store.save(token)
        store.saveFutileRenewal(futile)
        return token
    }

    public static func handoffURL(apiBaseURL: URL, state: String) -> URL {
        var components = URLComponents(url: ServerURL.join(apiBaseURL, "native/access-handoff"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "state", value: state)]
        return components.url!
    }

    public static func token(fromCallback url: URL, state: String) throws -> String {
        guard url.scheme == callbackScheme, url.path == callbackPath,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { throw ZimmerError.signIn("The edge sign-in came back to the wrong place.") }
        let query = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        guard query["state"] == state else {
            throw ZimmerError.signIn("The edge sign-in came back for a different request. Try again.")
        }
        // The token is in the fragment, form-encoded: `#cf_access_token=<jwt>`.
        var fragment = URLComponents()
        fragment.percentEncodedQuery = components.percentEncodedFragment
        let fields = Dictionary((fragment.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        guard let token = fields["cf_access_token"], !token.isEmpty, expiry(of: token) != nil else {
            throw ZimmerError.signIn("The edge sign-in came back without a usable token.")
        }
        return token
    }

    /// The JWT's `exp`, read without checking the signature — the edge checks it; the app
    /// only needs to know when to renew.
    public static func expiry(of jwt: String) -> Date? { date("exp", in: jwt) }

    private static func date(_ claim: String, in jwt: String) -> Date? {
        let parts = jwt.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let seconds = (object[claim] as? NSNumber)?.doubleValue
        else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}

/// When the phone reminds its person to open Zimmer, so the edge credential is renewed for the car, which
/// cannot renew it: an hour into the renewal window, by which time any open of the phone's screen asks to
/// renew it. When that has been tried and gained nothing (`FutileRenewal`),
/// opening Zimmer early does not help, so the reminder comes just after the expiry, when it does.
/// The date follows from the credential alone, so scheduling it again after every read changes nothing, and
/// a renewal moves it to the new credential's.
///
/// Only for a credential with the full week's window (one that lives 28 days or more). A shorter-lived
/// one would bring the notification round every few days, or every day for a 24-hour one; there the car's
/// own *Sign in on your phone* is what says it lapsed.
public struct EdgeRenewalReminder: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        /// The credential has about a week left, and renewing it early has not been tried.
        case endsInAWeek
        /// The credential has ended, after renewing it early gained nothing.
        case ended
    }

    public let date: Date
    public let reason: Reason

    /// How far into `CloudflareAccessCredential.refreshWindow` the early reminder comes.
    static let into: TimeInterval = 60 * 60
    /// How long after the expiry the late one comes, so that opening Zimmer from it renews.
    static let afterExpiry: TimeInterval = 60

    /// Nil with no credential or a short-lived one, or once the moment has passed: the car says to sign in
    /// on the phone if it is refused.
    public static func next(token: String?, futileRenewal: FutileRenewal?, now: Date = Date()) -> EdgeRenewalReminder? {
        guard let token, let expiry = CloudflareAccessCredential.expiry(of: token),
              futileRenewal?.isLongLived ?? CloudflareAccessCredential.isLongLived(token)
        else { return nil }
        let reminder = futileRenewal != nil
            ? EdgeRenewalReminder(date: expiry.addingTimeInterval(afterExpiry), reason: .ended)
            : EdgeRenewalReminder(date: expiry.addingTimeInterval(into - CloudflareAccessCredential.refreshWindow), reason: .endsInAWeek)
        return reminder.date > now ? reminder : nil
    }
}
