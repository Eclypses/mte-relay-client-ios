import XCTest
@testable import Relay
@testable import RelayWire

/// The route header, and what replaced the routing token.
///
/// The previous generation carried an opaque value the relay minted at auth and the client
/// echoed on every later call, purely for replica stickiness. Section 11 collapses it into
/// the identity: `X-MTE-Relay-Route` is the client id hex, derived from the token and
/// stable for the client's life. So there is nothing to mint, nothing to echo, and no way
/// for the two to disagree.
///
/// This still matters as much as it did. A consistent hash in front of a multi-replica
/// relay keeps one client reaching the replica holding its pair state; a client sending the
/// wrong value, or a different value per request, scatters its pairs and starts collecting
/// pair-not-found under load.
final class RelayRoutingTokenTests: XCTestCase {

    /// Fake relay: records each request and answers auth with a real token and discovery.
    private final class RecordingHTTPClient: RelayHTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []

        var requests: [URLRequest] {
            lock.lock(); defer { lock.unlock() }
            return _requests
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            lock.lock(); _requests.append(request); lock.unlock()
            let response = HTTPURLResponse(url: request.url!,
                                           statusCode: 200,
                                           httpVersion: nil,
                                           headerFields: [:])!
            return (Data(TestFixtures.authResponseJSON.utf8), response)
        }

        func makeStreamingSession(delegate: URLSessionDelegate,
                                  delegateQueue: OperationQueue?) -> URLSession {
            URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: delegateQueue)
        }
    }

    private func route(_ client: RecordingHTTPClient, at index: Int = 0) -> String? {
        client.requests[index].value(forHTTPHeaderField: Discovery.routeHeader)
    }

    private var token: Token {
        get throws { try Token.parse(TestFixtures.tokenText) }
    }

    /// Mandatory, camelCase, plural, and a query parameter rather than a header -- a header
    /// would add a CORS preflight to every cross-origin auth. Omitting it is how a
    /// pre-version-2 SDK identifies itself, and the relay answers 478.
    func testAuthNamesTheFrameVersionsItSpeaks() async throws {
        let client = RecordingHTTPClient()

        _ = try await PairingHelper.verifyRelayServer(hostUrl: "https://relay.invalid",
                                                      currentClientId: "",
                                                      httpClient: client)

        let url = try XCTUnwrap(client.requests.first?.url)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual("/api/mte-relay", components.path)
        XCTAssertEqual("2", components.queryItems?.first { $0.name == "frameVersions" }?.value)
    }

    /// A first authentication has no client id to route on yet.
    func testAFirstAuthenticationSendsNoRouteHeader() async throws {
        let client = RecordingHTTPClient()

        _ = try await PairingHelper.verifyRelayServer(hostUrl: "https://relay.invalid",
                                                      currentClientId: "",
                                                      httpClient: client)

        XCTAssertNil(route(client))
        XCTAssertNil(URLComponents(url: try XCTUnwrap(client.requests.first?.url),
                                   resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "clientId" })
    }

    /// A refresh presents its token, and routes on it so the call reaches the replica
    /// holding this client's pair state.
    func testARefreshPresentsTheTokenAndRoutesOnIt() async throws {
        let client = RecordingHTTPClient()
        let token = try token

        _ = try await PairingHelper.verifyRelayServer(hostUrl: "https://relay.invalid",
                                                      currentClientId: token.text,
                                                      httpClient: client)

        XCTAssertEqual(token.clientIdHex, route(client))
        let components = URLComponents(url: try XCTUnwrap(client.requests.first?.url),
                                       resolvingAgainstBaseURL: false)
        XCTAssertEqual(token.text, components?.queryItems?.first { $0.name == "clientId" }?.value)
    }

    /// The header is the client id hex: 32 characters, the same value every call, and
    /// derived rather than carried.
    func testTheRouteValueIsTheClientIdHex() throws {
        let token = try token
        let headers = PairingHelper.routeHeaders(token)

        XCTAssertEqual([Discovery.routeHeader: token.clientIdHex], headers)
        XCTAssertEqual(32, token.clientIdHex.count)
        // Derived from the token, so a second call cannot produce a different value.
        XCTAssertEqual(headers, PairingHelper.routeHeaders(token))
    }

    /// The auth response is read with the wire parser, so it gets the same strictness as
    /// everything else on the wire -- including a refusal of duplicate keys.
    func testAuthYieldsATokenAndDiscovery() async throws {
        let client = RecordingHTTPClient()

        let auth = try await PairingHelper.verifyRelayServer(hostUrl: "https://relay.invalid",
                                                             currentClientId: "",
                                                             httpClient: client)

        XCTAssertEqual(TestFixtures.tokenText, auth.token.text)
        XCTAssertEqual(40, auth.token.raw.count)
        XCTAssertEqual(2, auth.discovery.selectFrameVersion())
        // Both pairing inputs arrived; a session cannot pair without them.
        XCTAssertEqual(-63, auth.discovery.sequenceWindow)
        XCTAssertEqual(1000, auth.discovery.timeWindow)
    }
}
