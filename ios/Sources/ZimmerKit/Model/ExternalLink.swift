import Foundation

/// A link another app, or iOS itself, opened Zimmer with.
///
/// Three shapes:
/// - `https://<deployment>/<page>` — a universal link: a tapped link to a page the deployment's
///   `apple-app-site-association` claims, on a host the build's associated-domains entitlement
///   names. iOS hands the app only those, so any https URL that arrives is taken as a page.
/// - `zimmer://open?url=<percent-encoded https URL>` — any page of any deployment, the one
///   other apps send (Strad's composer, the web UI's "Open in app" bar). The web URL says which
///   deployment it is on. It works whether or not universal links are set up.
/// - `zimmer://sessions/<id or slug>` — a session on whichever deployment is in front.
///
/// Anything else, or a `url` that is not https, is not an `ExternalLink` and is ignored.
public enum ExternalLink: Hashable, Sendable {
    /// A page of the web UI, by its full https URL.
    case page(URL)
    /// A page of the deployment in front, by its path.
    case path(String)

    /// The scheme registered in the app's `CFBundleURLTypes`. Not the OAuth callback scheme
    /// (`OAuthSignIn.callbackScheme`), which `ASWebAuthenticationSession` catches itself and no
    /// other app is meant to open.
    public static let scheme = "zimmer"

    public init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        if components.scheme?.lowercased() == "https" {
            guard let host = components.host, !host.isEmpty else { return nil }
            self = .page(url)
            return
        }
        guard components.scheme?.lowercased() == Self.scheme else { return nil }
        let segments = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        switch components.host?.lowercased() {
        case "open":
            // `queryItems` has already undone the percent-encoding.
            guard segments.isEmpty,
                  let raw = components.queryItems?.first(where: { $0.name == "url" })?.value,
                  let page = URLComponents(string: raw),
                  page.scheme?.lowercased() == "https",
                  let host = page.host, !host.isEmpty,
                  let pageURL = page.url
            else { return nil }
            self = .page(pageURL)
        case "sessions":
            guard segments.count == 1, Self.isPathSegment(segments[0]) else { return nil }
            self = .path("/sessions/\(segments[0])")
        default:
            return nil
        }
    }

    /// An id or a slug: what `ZimmerLink` decides between. Nothing that could leave the page.
    private static func isPathSegment(_ segment: String) -> Bool {
        segment.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
    }
}

extension DeploymentList {
    /// The deployment whose pages `url` is on, the one in front first when two would match.
    public func deployment(serving url: URL) -> Deployment? {
        if let active, active.origins.serves(url) { return active }
        return deployments.first { $0.origins.serves(url) }
    }
}
