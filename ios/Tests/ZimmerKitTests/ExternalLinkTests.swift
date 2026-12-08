import XCTest
@testable import ZimmerKit

/// A `zimmer://` link from another app names a web page, or a session on the deployment in
/// front; anything else is ignored. And the page's host picks the deployment that opens it.
final class ExternalLinkTests: XCTestCase {
    private func link(_ raw: String) -> ExternalLink? {
        ExternalLink(url: URL(string: raw)!)
    }

    func testTheOpenFormCarriesAPercentEncodedWebURL() {
        XCTAssertEqual(link("zimmer://open?url=https%3A%2F%2Fzimmer.tadasant.com%2Fsessions%2F123"),
                       .page(URL(string: "https://zimmer.tadasant.com/sessions/123")!))
        XCTAssertEqual(link("ZIMMER://OPEN?url=https%3A%2F%2Fzimmer.example.com%2Fsessions%2F123%3Ftab%3Dnotes%23message-4"),
                       .page(URL(string: "https://zimmer.example.com/sessions/123?tab=notes#message-4")!),
                       "the scheme and host are case-insensitive, and the page keeps its query and fragment")
        XCTAssertEqual(link("zimmer://open?url=https://zimmer.example.com/sessions/123"),
                       .page(URL(string: "https://zimmer.example.com/sessions/123")!),
                       "an unencoded page with no query of its own still reads; senders should encode")
        XCTAssertEqual(link("zimmer://open?other=1&url=https%3A%2F%2Fzimmer.example.com%2F"),
                       .page(URL(string: "https://zimmer.example.com/")!))
    }

    func testTheOpenFormRefusesAnythingButAnHttpsPage() {
        XCTAssertNil(link("zimmer://open"))
        XCTAssertNil(link("zimmer://open?url="))
        XCTAssertNil(link("zimmer://open?url=not%20a%20url"))
        XCTAssertNil(link("zimmer://open?url=http%3A%2F%2Fzimmer.example.com%2Fsessions%2F1"), "plain http")
        XCTAssertNil(link("zimmer://open?url=javascript%3Aalert(1)"))
        XCTAssertNil(link("zimmer://open?url=file%3A%2F%2F%2Fetc%2Fpasswd"))
        XCTAssertNil(link("zimmer://open?url=https%3A%2F%2F%2Fsessions%2F1"), "no host")
        XCTAssertNil(link("zimmer://open/extra?url=https%3A%2F%2Fzimmer.example.com%2F"))
    }

    func testAUniversalLinkIsThePageItself() {
        XCTAssertEqual(link("https://zimmer.example.com/sessions/123"),
                       .page(URL(string: "https://zimmer.example.com/sessions/123")!))
        XCTAssertEqual(link("HTTPS://zimmer.example.com/sessions/123?tab=notes#message-4"),
                       .page(URL(string: "HTTPS://zimmer.example.com/sessions/123?tab=notes#message-4")!),
                       "the page keeps its query and fragment")
        XCTAssertNil(link("http://zimmer.example.com/sessions/1"), "plain http is never a universal link")
        XCTAssertNil(link("https:///sessions/1"), "no host")
    }

    func testTheBareFormIsASessionOnTheDeploymentInFront() {
        XCTAssertEqual(link("zimmer://sessions/123"), .path("/sessions/123"))
        XCTAssertEqual(link("zimmer://sessions/123/"), .path("/sessions/123"))
        XCTAssertEqual(link("zimmer://sessions/fix-ios-links"), .path("/sessions/fix-ios-links"))
        XCTAssertNil(link("zimmer://sessions"))
        XCTAssertNil(link("zimmer://sessions/123/edit"))
        XCTAssertNil(link("zimmer://sessions/..%2Fsettings"))
        XCTAssertNil(link("zimmer://sessions/Fix_Links"))
    }

    func testOtherSchemesAndHostsAreNotOurs() {
        XCTAssertNil(link("com.tadasant.zimmer:/oauth/callback?code=x&state=y"), "the OAuth callback is not a link to open")
        XCTAssertNil(link("zimmer://settings"))
        XCTAssertNil(link("zimmer:open?url=https%3A%2F%2Fzimmer.example.com%2F"))
    }

    func testOriginsServeTheirOwnHttpsPages() {
        let origins = ServerOrigins(web: URL(string: "https://zimmer.example.com")!,
                                    api: URL(string: "https://zimmer-app.example.com")!)
        XCTAssertTrue(origins.serves(URL(string: "https://zimmer.example.com/sessions/1")!))
        XCTAssertTrue(origins.serves(URL(string: "https://ZIMMER.example.com:443/sessions/1")!))
        XCTAssertTrue(origins.serves(URL(string: "https://zimmer-app.example.com/sessions/1")!))
        XCTAssertFalse(origins.serves(URL(string: "http://zimmer.example.com/sessions/1")!))
        XCTAssertFalse(origins.serves(URL(string: "https://zimmer.example.com:8443/sessions/1")!))
        XCTAssertFalse(origins.serves(URL(string: "https://evil.example.com/sessions/1")!))
    }

    func testThePageHostPicksTheDeployment() {
        let workshop = Deployment(id: "workshop", name: "Workshop", origins: ServerOrigins(web: URL(string: "https://workshop.example.com")!))
        let lab = Deployment(id: "lab", name: "Lab", origins: ServerOrigins(web: URL(string: "https://lab.example.com")!,
                                                                            api: URL(string: "https://lab-app.example.com")!))
        let list = DeploymentList([workshop, lab], activeID: "workshop")
        XCTAssertEqual(list.deployment(serving: URL(string: "https://workshop.example.com/sessions/1")!)?.id, "workshop")
        XCTAssertEqual(list.deployment(serving: URL(string: "https://lab.example.com/sessions/1")!)?.id, "lab")
        XCTAssertEqual(list.deployment(serving: URL(string: "https://lab-app.example.com/sessions/1")!)?.id, "lab")
        XCTAssertNil(list.deployment(serving: URL(string: "https://elsewhere.example.com/sessions/1")!))
    }
}
