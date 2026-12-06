import Foundation

/// What the app asks of Zimmer. A protocol so screens and tests can run against
/// `FakeZimmerAPI` with no server and no sign-in.
public protocol ZimmerAPI: SessionActionsAPI, SessionDetailExtrasAPI, CatalogAPI, OperationsAPI, OperationsActionsAPI, AttachmentsAPI, InteractionAPI, AppSettingsAPI, AccountAPI, DecisionsAPI, InferenceAPI, LiveAPI {
    func sessions(_ filter: SessionFilter) async throws -> [SessionSummary]
    func session(_ id: Int) async throws -> SessionDetail
    /// A session by the slug its web page is spelled with, which the server resolves as it
    /// resolves an id: how a link to `/sessions/<slug>` finds the session to open.
    func session(slug: String) async throws -> SessionDetail
    /// The newest `limit` messages (the server caps it at 200), whole, and how many there are.
    func conversation(_ id: Int, limit: Int) async throws -> Conversation
    /// The `limit` messages just before position `before`: *Show earlier*, past the cap.
    func earlierMessages(_ id: Int, before: Int, limit: Int) async throws -> Conversation
    /// The session, read as a person opening it: its notifications are marked read and it is
    /// touched as last touched, as the dashboard's page does (`viewed=true`).
    func openSession(_ id: Int) async throws -> SessionDetail
    func followUp(_ id: Int, prompt: String) async throws -> FollowUpResult
    /// A follow-up that says where it came from — CarPlay's voice loop, which knows the
    /// words were spoken. See `ClientSource`.
    func followUp(_ id: Int, prompt: String, from source: ClientSource) async throws -> FollowUpResult
    func archive(_ id: Int) async throws -> SessionSummary
    /// Start a Quick Router session from a plain-language request, with what the web
    /// bubble's Advanced accordion and attach buttons add; returns its id.
    func startQuickRouter(_ request: QuickRouterRequest) async throws -> Int
    /// The same start, saying how the words were produced (`ClientSource.Modality`; nil
    /// claims nothing), and answered with the new session's URL as well as its id — what
    /// the *Ask Zimmer* shortcut hands back to the Shortcut that ran it.
    func startQuickRouter(_ request: QuickRouterRequest, modality: ClientSource.Modality?) async throws -> QuickRouterStart
    /// Register this phone for push notifications (idempotent: an upsert on the token).
    func registerDevice(token: String, environment: APNsEnvironment, deviceName: String?, appVersion: String?) async throws
    /// Unregister it, on sign-out.
    func unregisterDevice(token: String) async throws
    /// Tell Zimmer what stopped this phone short of a registration, so it lands in the
    /// server's logs at WARN rather than only in the phone's.
    func reportPushFailure(stage: PushFailureStage, error: String?, environment: APNsEnvironment,
                           deviceName: String?, appVersion: String?) async throws
}

extension ZimmerAPI {
    /// A client that cannot say where a message came from sends it as any other.
    public func followUp(_ id: Int, prompt: String, from source: ClientSource) async throws -> FollowUpResult {
        try await followUp(id, prompt: prompt)
    }

    /// A client that cannot say where a start came from, or read its URL, starts it as any other.
    public func startQuickRouter(_ request: QuickRouterRequest, modality: ClientSource.Modality?) async throws -> QuickRouterStart {
        QuickRouterStart(sessionID: try await startQuickRouter(request), sessionURL: nil)
    }

    /// The page's first read: the newest hundred.
    public func conversation(_ id: Int) async throws -> Conversation {
        try await conversation(id, limit: Conversation.pageSize)
    }
}

/// Zimmer's REST API (`/api/v1`), called with the signed-in grant's access token.
///
/// No Swift client is generated: Zimmer publishes no OpenAPI document, so the few
/// responses the app reads are decoded by hand-written `Codable` types whose fields beyond
/// the essentials are optional.
public struct ZimmerHTTPClient: ZimmerAPI {
    private let auth: AuthSession
    private let transport: HTTPTransport
    private let edge: EdgeCredential
    private var source: ClientSource

    /// - Parameter source: what every request says about where it comes from (see
    ///   `ClientSource`); the app passes its version.
    public init(auth: AuthSession, transport: HTTPTransport, edge: EdgeCredential = NoEdgeCredential(),
                source: ClientSource = .app(version: nil)) {
        self.auth = auth
        self.transport = transport
        self.edge = edge
        self.source = source
    }

    public func sessions(_ filter: SessionFilter) async throws -> [SessionSummary] {
        let response: SessionListResponse = try await get("/api/v1/sessions", query: filter.query)
        return SessionOrdering.sorted(response.sessions)
    }

    public func session(_ id: Int) async throws -> SessionDetail {
        let segment = ZimmerPathComponent(String(id))
        let response: SessionShowResponse = try await get("/api/v1/sessions/\(segment)")
        return response.detail
    }

    public func session(slug: String) async throws -> SessionDetail {
        let segment = ZimmerPathComponent(slug)
        let response: SessionShowResponse = try await get("/api/v1/sessions/\(segment)")
        return response.detail
    }

    public func conversation(_ id: Int, limit: Int) async throws -> Conversation {
        let segment = ZimmerPathComponent(String(id))
        let response: ConversationResponse = try await get("/api/v1/sessions/\(segment)/conversation", query: ["limit": String(limit), "full_content": "true"])
        return response.conversation
    }

    public func earlierMessages(_ id: Int, before: Int, limit: Int) async throws -> Conversation {
        let segment = ZimmerPathComponent(String(id))
        let response: ConversationResponse = try await get("/api/v1/sessions/\(segment)/conversation",
                                                           query: ["limit": String(limit), "before": String(before), "full_content": "true"])
        return response.conversation
    }

    public func openSession(_ id: Int) async throws -> SessionDetail {
        let segment = ZimmerPathComponent(String(id))
        let response: SessionShowResponse = try await get("/api/v1/sessions/\(segment)", query: ["viewed": "true"])
        return response.detail
    }

    public func followUp(_ id: Int, prompt: String) async throws -> FollowUpResult {
        try await followUp(id, prompt: prompt, from: source)
    }

    public func followUp(_ id: Int, prompt: String, from source: ClientSource) async throws -> FollowUpResult {
        let segment = ZimmerPathComponent(String(id))
        let response: FollowUpResponse = try await post("/api/v1/sessions/\(segment)/follow_up", json: ["prompt": prompt], source: source)
        let queued = response.enqueued_message != nil
        return FollowUpResult(queued: queued, message: response.message ?? (queued ? "Queued" : "Sent"))
    }

    /// A copy whose every request names `surface`, with this client's version; the car never
    /// claims a modality here, because a Live call's is the conversation's own.
    public func live(from surface: ClientSource.Surface) -> any LiveAPI {
        var client = self
        client.source = surface == .carplay ? source.onCarPlay(modality: nil) : .app(version: source.version)
        return client
    }

    public func archive(_ id: Int) async throws -> SessionSummary {
        let segment = ZimmerPathComponent(String(id))
        let response: ArchiveResponse = try await post("/api/v1/sessions/\(segment)/archive", json: [:])
        return response.session
    }

    public func startQuickRouter(_ request: QuickRouterRequest) async throws -> Int {
        try await startQuickRouter(request, modality: nil).sessionID
    }

    public func startQuickRouter(_ request: QuickRouterRequest, modality: ClientSource.Modality?) async throws -> QuickRouterStart {
        var said = source
        said.modality = modality
        let response: QuickRouterResponse = try await post("/api/v1/quick_router", json: request.json, source: said)
        return QuickRouterStart(sessionID: response.session_id, sessionURL: response.session_url.flatMap(URL.init(string:)))
    }

    public func registerDevice(token: String, environment: APNsEnvironment, deviceName: String?, appVersion: String?) async throws {
        var json: [String: Any] = ["token": token, "environment": environment.rawValue]
        if let deviceName { json["device_name"] = deviceName }
        if let appVersion { json["app_version"] = appVersion }
        let _: DeviceRegistration.Response = try await post("/api/v1/apns_devices", json: json)
    }

    public func unregisterDevice(token: String) async throws {
        let segment = ZimmerPathComponent(token)
        _ = try await perform(method: "DELETE", path: "/api/v1/apns_devices/\(segment)", query: [:], body: nil)
    }

    public func reportPushFailure(stage: PushFailureStage, error: String?, environment: APNsEnvironment,
                                  deviceName: String?, appVersion: String?) async throws {
        var json: [String: Any] = ["stage": stage.rawValue, "environment": environment.rawValue]
        if let error { json["error"] = error }
        if let deviceName { json["device_name"] = deviceName }
        if let appVersion { json["app_version"] = appVersion }
        let body = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        _ = try await perform(method: "POST", path: "/api/v1/apns_devices/failure", query: [:], body: body)
    }

    // MARK: - Plumbing

    func get<T: Decodable>(_ path: String, query: [String: String] = [:]) async throws -> T {
        try await send(method: "GET", path: path, query: query, body: nil)
    }

    func post<T: Decodable>(_ path: String, json: [String: Any], source: ClientSource? = nil) async throws -> T {
        let body = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        return try await send(method: "POST", path: path, query: [:], body: body, source: source)
    }

    private func send<T: Decodable>(method: String, path: String, query: [String: String], body: Data?,
                                    source: ClientSource? = nil) async throws -> T {
        let response = try await perform(method: method, path: path, query: query, body: body, source: source)
        do {
            return try ZimmerJSON.decoder.decode(T.self, from: response.body)
        } catch {
            throw ZimmerError.decoding("\(path): \(error)")
        }
    }

    /// One call, with at most one retry for each of the two credentials that can be
    /// renewed: the edge's (an access proxy's refusal) and Zimmer's own (a 401 on a token
    /// the clock thought was still good, e.g. after the grant was refreshed elsewhere).
    /// Only the token endpoint can end the sign-in; a 401 here never does.
    /// `accepting` names non-2xx statuses whose body the caller reads itself (an invoke's 409
    /// carries the pending session) rather than having them thrown.
    /// `source` overrides the client's own `ClientSource` for this one call.
    func perform(method: String, path: String, query: [String: String], body: Data?, accepting: Set<Int> = [],
                 source: ClientSource? = nil) async throws -> HTTPResponse {
        guard let origins = await auth.signIn?.origins else { throw ZimmerError.unauthorized }
        let baseURL = origins.api
        guard let url = HTTPEndpoint(method: method, path: path, query: query).url(relativeTo: baseURL) else {
            throw ZimmerError.notConfigured
        }
        var retriedEdge = false
        var retriedToken = false
        while true {
            var request = HTTPRequest(url: url, method: method, headers: ["Accept": "application/json"], body: body)
            if body != nil { request.headers["Content-Type"] = "application/json" }
            request.headers.merge((source ?? self.source).headers) { _, new in new }
            request.headers["Authorization"] = "Bearer \(try await auth.accessToken())"
            await request.apply(edge)

            let response: HTTPResponse
            do {
                response = try await transport.send(request)
            } catch {
                throw ZimmerError.transport(error)
            }

            if EdgeRefusal.isEdgeRefusal(response) {
                if !retriedEdge, await edge.reauthenticate() { retriedEdge = true; continue }
                throw ZimmerError.edgeRefusal(for: origins)
            }
            if EdgeRefusal.isEdgeNotRouted(response) { throw ZimmerError.edgeNotRouted(path) }
            if response.statusCode == 401 {
                if !retriedToken { retriedToken = true; try await auth.refresh(); continue }
                // A 401 on a token the server issued a moment ago is this endpoint refusing
                // the app's token, not the sign-in ending: that answer comes from the token
                // endpoint, which `refresh()` just read. Signing out here would turn one
                // closed endpoint into "sign in again".
                let envelope = try? JSONDecoder().decode(APIErrorEnvelope.self, from: response.body)
                throw ZimmerError.http(status: 401, message: envelope?.message)
            }
            guard (200..<300).contains(response.statusCode) || accepting.contains(response.statusCode) else {
                if ZimmerError.gatewayTimeoutStatuses.contains(response.statusCode) { throw ZimmerError.timedOut }
                let envelope = try? JSONDecoder().decode(APIErrorEnvelope.self, from: response.body)
                throw ZimmerError.http(status: response.statusCode, message: envelope?.message)
            }
            return response
        }
    }
}

public enum ZimmerJSON {
    /// Rails renders `iso8601` timestamps, with or without fractional seconds.
    public static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let raw = try decoder.singleValueContainer().decode(String.self)
            if let date = parseDate(raw) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not ISO 8601: \(raw)"))
        }
        return decoder
    }()

    public static func parseDate(_ raw: String) -> Date? {
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: raw) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: raw)
    }
}
