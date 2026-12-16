import XCTest
@testable import Relay

/// Cookies are not a convenience here. A relay running as several replicas is fronted by a
/// load balancer that pins each client with a cookie set on the auth response; it has to come
/// back on the pair request that follows, or the pairs a client just created sit on a replica
/// its next request may not reach, and the relay serves pair state from Redis or answers 562.
///
/// The property that makes that work is that the control-plane session and the streaming
/// sessions share one cookie store. These pin it, and pin that the platform's own switch is
/// the way to turn cookies off.
final class RelayCookieBehaviourTests: XCTestCase {

    private final class Delegate: NSObject, URLSessionDelegate {}

    private func streamingSession(_ client: URLSessionRelayHTTPClient) -> URLSession {
        client.makeStreamingSession(delegate: Delegate(), delegateQueue: nil)
    }

    func testCookiesAreOnByDefault() {
        let client = URLSessionRelayHTTPClient()
        let session = streamingSession(client)
        defer { session.invalidateAndCancel() }

        XCTAssertTrue(session.configuration.httpShouldSetCookies,
                      "relay traffic must carry cookies out of the box")
        XCTAssertNotNil(session.configuration.httpCookieStorage,
                        "there must be somewhere to keep them")
    }

    func testTheDefaultStoreIsNotTheAppsSharedStorage() {
        // Relay cookies are the relay's business: an affinity cookie and whatever an origin
        // sets through it. Mixing them into HTTPCookieStorage.shared would put them alongside
        // the host app's own traffic and write them to disk, neither of which is wanted.
        let session = streamingSession(URLSessionRelayHTTPClient())
        defer { session.invalidateAndCancel() }

        XCTAssertFalse(session.configuration.httpCookieStorage === HTTPCookieStorage.shared,
                       "the default configuration should keep its own in-memory store")
    }

    func testTheControlPlaneAndStreamingSessionsShareOneStore() {
        // The property the whole feature rests on: a cookie set on the auth response has to be
        // on the frame POST that follows, and those go out on different sessions.
        let client = URLSessionRelayHTTPClient()
        let first = streamingSession(client)
        let second = streamingSession(client)
        defer { first.invalidateAndCancel(); second.invalidateAndCancel() }

        XCTAssertTrue(first.configuration.httpCookieStorage === second.configuration.httpCookieStorage,
                      "every relay session must see the same cookies")
    }

    func testACookieStoredOnOneSessionIsVisibleToAnother() {
        let client = URLSessionRelayHTTPClient()
        let session = streamingSession(client)
        defer { session.invalidateAndCancel() }
        let storage = try! XCTUnwrap(session.configuration.httpCookieStorage)

        // Stands in for the affinity cookie a load balancer sets on the auth response.
        let cookie = HTTPCookie(properties: [
            .name: "AWSALB", .value: "replica-1",
            .domain: "relay.example.com", .path: "/",
        ])!
        storage.setCookie(cookie)

        let other = streamingSession(client)
        defer { other.invalidateAndCancel() }
        let url = URL(string: "https://relay.example.com/")!
        let visible = other.configuration.httpCookieStorage?.cookies(for: url) ?? []

        XCTAssertEqual(visible.map(\.value), ["replica-1"],
                       "a later relay call must send the cookie an earlier one received")
    }

    func testHttpShouldSetCookiesFalseIsTheOffSwitch() {
        // No library flag: the platform already has one, and a second way to say the same
        // thing could only disagree with the first.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        let session = streamingSession(URLSessionRelayHTTPClient(configuration: configuration))
        defer { session.invalidateAndCancel() }

        XCTAssertFalse(session.configuration.httpShouldSetCookies)
    }

    func testACallerCanOptIntoTheAppsSharedStorage() {
        let configuration = URLSessionConfiguration.default
        let session = streamingSession(URLSessionRelayHTTPClient(configuration: configuration))
        defer { session.invalidateAndCancel() }

        XCTAssertTrue(session.configuration.httpCookieStorage === HTTPCookieStorage.shared,
                      "a caller wanting app-wide cookies passes a .default configuration")
    }

    // MARK: Set-Cookie inside the frame

    func testSetCookieInsideTheFrameReachesTheCaller() {
        // The relay hoists Set-Cookie onto the real response only when the domain enables
        // forwardBrowserCookies. With it off the cookie stays in the frame, and it is the
        // origin's header like any other: the caller sees it, as it would without the relay.
        let merged = RelayHeaderPolicy.mergeResponseHeaders(
            transport: [:],
            frame: ["Set-Cookie": "session=abc; Path=/", "Content-Type": "application/json"])

        XCTAssertEqual(merged["Set-Cookie"], "session=abc; Path=/")
        XCTAssertEqual(merged["Content-Type"], "application/json")
    }

    // MARK: what the caller sees

    func testTheOriginsHeadersArriveFromBothChannels() {
        // A v5 relay moves some of the origin's response out of the frame onto the real HTTP
        // response — Set-Cookie under forward_browser_cookies — so a caller who would have seen
        // those headers without the relay still does.
        let merged = RelayHeaderPolicy.mergeResponseHeaders(
            transport: ["Set-Cookie": "session=abc"],
            frame: ["X-From-Origin": "yes"])

        XCTAssertEqual(merged["X-From-Origin"], "yes")
        XCTAssertEqual(merged["Set-Cookie"], "session=abc")
    }

    func testTheRelaysOwnHopHeadersAreHidden() {
        let merged = RelayHeaderPolicy.mergeResponseHeaders(
            transport: [
                "X-MTE-Relay-Route": "replica-7",
                "Content-Type": "application/octet-stream",
                "Content-Length": "9999",
                "Server": "nginx",
            ],
            frame: [:])

        // The routing token is the relay addressing this client; the origin never sent it.
        XCTAssertNil(merged["X-MTE-Relay-Route"])
        // Content-* on the hop describe the frame — the type is always octet-stream and the
        // length is the encrypted frame's — so letting them through would misdescribe the body
        // the caller is holding whenever the origin sent none of its own.
        XCTAssertNil(merged["Content-Type"])
        XCTAssertNil(merged["Content-Length"])
        // Anything else the hop said is ordinary and stays.
        XCTAssertEqual(merged["Server"], "nginx")
    }

    func testTheFrameWinsACollision() {
        // The frame is what the origin actually sent.
        let merged = RelayHeaderPolicy.mergeResponseHeaders(
            transport: ["X-Thing": "from-hop"],
            frame: ["X-Thing": "from-origin"])

        XCTAssertEqual(merged["X-Thing"], "from-origin")
    }

}
