import Foundation
@testable import ZimmerKit

/// A transport that answers from a script and records what it was asked.
final class ScriptedTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest) throws -> HTTPResponse

    private let lock = NSLock()
    private var handlers: [Handler]
    private(set) var requests: [HTTPRequest] = []

    init(_ handlers: [Handler]) { self.handlers = handlers }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let handler: Handler = try lock.withLock {
            requests.append(request)
            guard !handlers.isEmpty else { throw URLError(.cannotConnectToHost) }
            return handlers.removeFirst()
        }
        return try handler(request)
    }

    var sent: [HTTPRequest] { lock.withLock { requests } }
}

enum Fixtures {
    static let base = URL(string: "https://zimmer.example.test")!
    static let appHost = URL(string: "https://zimmer-app.example.test")!
    static let split = ServerOrigins(web: base, api: appHost)

    static func json(_ status: Int, _ object: Any, headers: [String: String] = ["content-type": "application/json"]) -> HTTPResponse {
        HTTPResponse(statusCode: status, headers: headers, body: try! JSONSerialization.data(withJSONObject: object))
    }

    static func tokens(access: String = "zmr_oat_a", refresh: String = "zmr_ort_r", expiresIn: Int = 3600) -> HTTPResponse {
        json(200, ["access_token": access, "refresh_token": refresh, "expires_in": expiresIn, "token_type": "Bearer"])
    }

    static func signedIn(expiresAt: Date = Date().addingTimeInterval(3600), origins: ServerOrigins = ServerOrigins(web: base)) -> InMemoryTokenStore {
        InMemoryTokenStore(StoredSignIn(origins: origins, tokens: OAuthTokens(accessToken: "zmr_oat_old", refreshToken: "zmr_ort_old", expiresAt: expiresAt)))
    }

    /// Cloudflare Access's refusal: an HTML page, not Zimmer's JSON envelope.
    static let accessRefusal = HTTPResponse(
        statusCode: 401,
        headers: ["server": "cloudflare", "content-type": "text/html", "cf-access-aud": "abc123"],
        body: Data("<html>Error ・ Cloudflare Access</html>".utf8)
    )

    /// Access's other shape: a redirect to its login page, which the transport does not follow.
    static let accessRedirect = HTTPResponse(
        statusCode: 302,
        headers: [
            "server": "cloudflare",
            "location": "https://tadasant.cloudflareaccess.com/cdn-cgi/access/login/zimmer-app.example.test?kid=x",
            "www-authenticate": "Cloudflare-Access resource_metadata=\"https://zimmer-app.example.test/.well-known/x\"",
        ]
    )

    /// A JWT-shaped string with the given `exp` (unsigned; the app never checks signatures).
    /// An Access JWT. `issued` is its `iat`, which Access always sends; nil leaves the claim out.
    static func jwt(exp: Date, issued: Date? = nil) -> String {
        func b64(_ object: [String: Any]) -> String {
            try! JSONSerialization.data(withJSONObject: object).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        var claims: [String: Any] = ["exp": Int(exp.timeIntervalSince1970), "iss": "https://tadasant.cloudflareaccess.com"]
        if let issued { claims["iat"] = Int(issued.timeIntervalSince1970) }
        return "\(b64(["alg": "RS256"])).\(b64(claims)).sig"
    }

    static func form(_ request: HTTPRequest) -> [String: String] {
        let body = String(decoding: request.body ?? Data(), as: UTF8.self)
        var fields: [String: String] = [:]
        for pair in body.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            fields[parts[0]] = parts.count > 1 ? parts[1].removingPercentEncoding : ""
        }
        return fields
    }
}

/// An edge credential that counts what it was asked and renews once.
final class RecordingEdge: EdgeCredential, @unchecked Sendable {
    private let lock = NSLock()
    private var renewals = 0
    let canRenew: Bool

    init(canRenew: Bool) { self.canRenew = canRenew }

    func headers() async -> [String: String] {
        let count = lock.withLock { renewals }
        return ["cf-access-token": "phone-token-\(count)", "Authorization": "must-not-win"]
    }

    func reauthenticate() async -> Bool {
        guard canRenew else { return false }
        lock.withLock { renewals += 1 }
        return true
    }

    var renewalCount: Int { lock.withLock { renewals } }
}

/// A transport that takes a while to answer, so concurrent callers genuinely overlap.
final class SlowTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let delay: UInt64
    private let response: HTTPResponse

    init(response: HTTPResponse, delayMilliseconds: UInt64 = 200) {
        self.response = response
        self.delay = delayMilliseconds * 1_000_000
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        lock.withLock { count += 1 }
        try await Task.sleep(nanoseconds: delay)
        return response
    }

    var requestCount: Int { lock.withLock { count } }
}

/// A token store whose reads can fail, as a Keychain read does before the phone's first
/// unlock: the item is there, the read returns nothing.
final class FlakyTokenStore: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: StoredSignIn?
    private var failing = false

    init(_ value: StoredSignIn?) { self.value = value }

    var failReads: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }

    func load() -> StoredSignIn? { lock.withLock { failing ? nil : value } }
    func save(_ signIn: StoredSignIn?) { lock.withLock { value = signIn } }
}
