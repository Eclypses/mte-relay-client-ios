import XCTest
@testable import RelayWire
@testable import Relay

/// `keepAliveInterval` was a public, validated setting — 60 to 600 seconds, rejected outside
/// that range — that nothing ever acted on. There was no `/api/mte-keepalive` call anywhere in
/// the library, so a client that went quiet returned to pairs the relay had already expired
/// and paid for a re-pair on its next request, or got a repair status to recover from.
///
/// These cover the call itself. The loop's scheduling is left to the on-device run, where a
/// real interval against a real relay is worth more than a faked clock.
final class RelayKeepAliveTests: XCTestCase {

    private final class RecordingHTTPClient: RelayHTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []
        private var _bodies: [Data] = []
        var status = 200

        var requests: [URLRequest] {
            lock.lock(); defer { lock.unlock() }
            return _requests
        }

        var bodies: [Data] {
            lock.lock(); defer { lock.unlock() }
            return _bodies
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            lock.lock()
            _requests.append(request)
            _bodies.append(request.httpBody ?? Data())
            let code = status
            lock.unlock()
            let response = HTTPURLResponse(url: request.url!,
                                           statusCode: code,
                                           httpVersion: nil,
                                           headerFields: nil)!
            return (Data("{\"touched\":2}".utf8), response)
        }

        func makeStreamingSession(delegate: URLSessionDelegate,
                                  delegateQueue: OperationQueue?) -> URLSession {
            URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: delegateQueue)
        }
    }

    private var token: Token {
        get throws { try Token((1...40).map { UInt8($0) }) }
    }

    /// One call refreshes every pair the client holds; `drop` names only what to delete.
    ///
    /// That is the whole change from the previous generation, which listed every pair id to
    /// keep and cost the relay two store calls per pair. A client that still sends `pairIds`
    /// gets 200 and no effect -- silently -- which is what makes this worth asserting on the
    /// bytes rather than on the call.
    func testKeepAliveNamesOnlyThePairsToDrop() async throws {
        let client = RecordingHTTPClient()
        let token = try token
        let drop = PairId.random()

        await PairingHelper.keepAlive(hostUrl: "https://relay.invalid",
                                      token: token,
                                      drop: [drop.text],
                                      httpClient: client)

        let request = try XCTUnwrap(client.requests.first)
        XCTAssertEqual(request.url?.path, "/api/mte-keepalive")
        XCTAssertEqual(request.httpMethod, "POST")
        // The route header is the client id hex, one value for the client's life.
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-MTE-Relay-Route"), token.clientIdHex)

        let body = String(decoding: try XCTUnwrap(client.bodies.first), as: UTF8.self)
        XCTAssertEqual(body, #"{"clientId":"\#(token.text)","drop":["\#(drop.text)"]}"#)
        XCTAssertFalse(body.contains("pairIds"), "pairIds gets 200 and no effect")
    }

    /// Matching the browser and TypeScript clients: an empty list is omitted, not sent.
    func testKeepAliveOmitsAnEmptyDropList() async throws {
        let client = RecordingHTTPClient()
        let token = try token

        await PairingHelper.keepAlive(hostUrl: "https://relay.invalid",
                                      token: token,
                                      httpClient: client)

        let body = String(decoding: try XCTUnwrap(client.bodies.first), as: UTF8.self)
        XCTAssertEqual(body, #"{"clientId":"\#(token.text)"}"#)
    }

    func testAFailedKeepAliveIsSwallowed() async throws {
        // A missed keep-alive is not a reason to fail anything the caller asked for; the next
        // request repairs the session if it has to. This would otherwise surface as an
        // unexplained error from a background task the caller never started.
        let client = RecordingHTTPClient()
        client.status = 500

        await PairingHelper.keepAlive(hostUrl: "https://relay.invalid",
                                      token: try token,
                                      httpClient: client)

        XCTAssertEqual(client.requests.count, 1, "it was attempted")
    }

    func testKeepAliveRouteIsTheOneTheRelayServes() {
        XCTAssertEqual(Discovery.keepaliveEndpoint, "/api/mte-keepalive",
                       "must match the relay's route, and the Android client's")
    }
}
