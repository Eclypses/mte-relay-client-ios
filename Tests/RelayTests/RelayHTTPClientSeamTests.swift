import XCTest
@testable import Relay

/// `Relay(httpClient:)` was a public parameter that did nothing: the client was stored on the
/// relay and on every host and never called once. Pairing used `URLSession.shared` and each
/// streaming path built its own session, so there was no single point where transport
/// behaviour could be set — which is what cookies, the routing token and discovery all need.
///
/// These pin that the seam is actually load-bearing. They are cheap to keep and they fail
/// loudly if any path is ever routed around it again, which is exactly how it decayed the
/// first time: nothing broke when it did.
final class RelayHTTPClientSeamTests: XCTestCase {

    /// Records what the transport is asked for and answers plausibly enough to get past auth.
    private final class RecordingHTTPClient: RelayHTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []
        private var _streamingSessions = 0

        var requestedPaths: [String] {
            lock.lock(); defer { lock.unlock() }
            return _requests.compactMap { $0.url?.path }
        }

        var streamingSessionCount: Int {
            lock.lock(); defer { lock.unlock() }
            return _streamingSessions
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            lock.lock(); _requests.append(request); lock.unlock()
            let response = HTTPURLResponse(url: request.url!,
                                           statusCode: 200,
                                           httpVersion: nil,
                                           headerFields: nil)!
            // Enough for the auth step to decode a clientId; the pair step that follows will
            // fail on this body, which is fine — the point is that the transport was reached.
            // A real 40-byte token and a real discovery object: frame v2 requires both, so a
            // stub that omits either is testing a response the relay never sends.
            return (Data(TestFixtures.authResponseJSON.utf8), response)
        }

        func makeStreamingSession(delegate: URLSessionDelegate,
                                  delegateQueue: OperationQueue?) -> URLSession {
            lock.lock(); _streamingSessions += 1; lock.unlock()
            return URLSession(configuration: .ephemeral,
                              delegate: delegate,
                              delegateQueue: delegateQueue)
        }
    }

    func testControlPlaneGoesThroughTheInjectedClient() async throws {
        let client = RecordingHTTPClient()

        // Driven at the control-plane helper rather than through `Relay.dataTask`, because a
        // full request first reads the stored host record from the keychain, which an unsigned
        // XCTest bundle cannot do (OSStatus -34018). That is a limit of this environment, not
        // of the transport — and going straight at the helper pins the seam more precisely
        // anyway, since it is the call that used to bypass it.
        let auth = try await PairingHelper.verifyRelayServer(hostUrl: "https://relay.invalid",
                                                             currentClientId: "",
                                                             httpClient: client)

        XCTAssertEqual(auth.token.text, TestFixtures.tokenText, "the injected client's response should be used")
        XCTAssertTrue(
            client.requestedPaths.contains { $0.hasSuffix("/api/mte-relay") },
            """
            Auth did not go through the injected client. Something is reaching the network \
            directly again — before this seam existed, pairing used URLSession.shared and the \
            injection point was decorative. Paths seen: \(client.requestedPaths)
            """
        )
    }

    func testTheDefaultClientBuildsStreamingSessionsFromOneConfiguration() {
        // The two halves of the transport have to agree about cookies, which they only do if
        // they come from the same configuration.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        let client = URLSessionRelayHTTPClient(configuration: configuration)

        final class Delegate: NSObject, URLSessionDelegate {}
        let session = client.makeStreamingSession(delegate: Delegate(), delegateQueue: nil)

        XCTAssertFalse(session.configuration.httpShouldSetCookies,
                       "a streaming session must inherit the caller's cookie policy")
        session.invalidateAndCancel()
    }

    func testTheDefaultConfigurationIsNotMutableFromOutside() {
        // A caller holding the configuration must not be able to change how sessions already
        // built from it behave; the client copies it on the way in.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = true
        let client = URLSessionRelayHTTPClient(configuration: configuration)

        configuration.httpShouldSetCookies = false

        final class Delegate: NSObject, URLSessionDelegate {}
        let session = client.makeStreamingSession(delegate: Delegate(), delegateQueue: nil)
        XCTAssertTrue(session.configuration.httpShouldSetCookies,
                      "the configuration should have been copied at init")
        session.invalidateAndCancel()
    }
}
