import XCTest
@testable import Relay

/// Frame version 2 on the data path, against a real relay with real MTE.
///
/// Hosted in a signed app because Relay keeps a host record in the keychain and an
/// unsigned XCTest bundle cannot reach it (OSStatus -34018) -- the same requirement the
/// README states for customers. The control-plane half of this verification lives in
/// `Tests/RelayTests/FrameV2LiveTests.swift`, which needs no keychain.
///
///     cd conformance && xcodegen generate
///     xcodebuild test -project RelayConformance.xcodeproj -scheme RelayConformance \
///       -destination "id=<sim>"
final class FrameV2ConformanceTests: XCTestCase {

    private let origin = ProcessInfo.processInfo.environment["MTE_RELAY_URL"]
        ?? "https://dev-mrs-v5-jsonplaceholder.eclypses.com"

    // MARK: The data path

    /// The upstream echoes what it received in its response headers, which is the only
    /// vantage point that can tell "the frame decrypted" from "the frame decrypted into
    /// the right request".
    private func send(
        _ route: String,
        method: String = "GET",
        body: Data? = nil,
        headers: [String: String] = [:]
    ) async throws -> (status: Int, headers: [String: String], body: Data) {
        let relay = try await Relay()
        var request = URLRequest(url: URL(string: origin + route)!)
        request.httpMethod = method
        request.httpBody = body
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }

        var status = -1
        var responseHeaders = [String: String]()
        var received = Data()

        for try await event in relay.request(with: request) {
            switch event {
            case .response(let http):
                status = http.statusCode
                responseHeaders = http.allHeaderFields.reduce(into: [:]) { out, entry in
                    if let key = entry.key as? String, let value = entry.value as? String {
                        out[key.lowercased()] = value
                    }
                }
            case .chunk(let data):
                received.append(data)
            }
        }
        return (status, responseHeaders, received)
    }

    func testAGetReachesTheOriginWithItsPathIntact() async throws {
        let result = try await send("/echo")

        XCTAssertEqual(200, result.status, String(decoding: result.body, as: UTF8.self))
        XCTAssertEqual("GET", result.headers["x-echo-method"])
        // The whole chain in one assertion: auth, Kyber pairing, REQUEST encode, relay
        // decrypt, origin, relay encrypt, RESPONSE and DATA decode.
        XCTAssertNotNil(result.headers["x-echo-headers"],
                        "the response must be a decrypted echo: \(result.headers.keys)")
    }

    func testAPostBodyReachesTheOriginByteForByte() async throws {
        let body = #"{"title":"frame v2","body":"live"}"#
        let result = try await send("/echo", method: "POST", body: Data(body.utf8),
                                    headers: ["Content-Type": "application/json"])

        XCTAssertEqual(200, result.status)
        XCTAssertEqual("POST", result.headers["x-echo-method"])
        // The DATA frames reassembled to exactly what was sent.
        XCTAssertEqual(body, String(decoding: result.body, as: UTF8.self))
    }

    /// A query string travels inside the encrypted path member, and the member carries no
    /// leading slash -- emitting one is 482 on every request, which is the defect the path
    /// vectors caught on Android before it ever ran.
    func testAQueryStringSurvivesInsideTheEncryptedPath() async throws {
        let result = try await send("/echo?postId=1&tag=a%2Bb")

        XCTAssertEqual(200, result.status)
        let query = try XCTUnwrap(result.headers["x-echo-query"])
        XCTAssertTrue(query.contains("postId"), query)
        // The encoding is carried through byte for byte rather than normalised: %2B is a
        // literal plus to the origin.
        XCTAssertTrue(query.contains("a+b"), query)
    }

    /// An encrypted header reaches the origin. Header names are lowercase on the wire in
    /// both directions, and Go canonicalises them again upstream.
    func testAnEncryptedHeaderReachesTheOrigin() async throws {
        let result = try await send("/echo", headers: ["X-Tenant-Id": "acme"])

        XCTAssertEqual(200, result.status)
        let echoed = try XCTUnwrap(result.headers["x-echo-headers"])
        XCTAssertTrue(echoed.lowercased().contains("x-tenant-id"), echoed)
        XCTAssertTrue(echoed.contains("acme"), echoed)
    }

    /// Several requests on one pool, so the codec operation counts on both sides have to
    /// stay in step. A drift of one desynchronises a pair permanently, and the symptom is
    /// a later request failing rather than this one -- which is why the loop matters.
    func testAPoolSurvivesRepeatedUse() async throws {
        for i in 0..<12 {
            let result = try await send("/echo?n=\(i)", method: "POST",
                                        body: Data("request-\(i)".utf8),
                                        headers: ["Content-Type": "text/plain"])
            XCTAssertEqual(200, result.status, "request \(i)")
            XCTAssertEqual("request-\(i)", String(decoding: result.body, as: UTF8.self), "request \(i)")
        }
    }

    /// A body over one frame has to span several DATA frames and reassemble in order.
    func testABodyLargerThanOneFrameSpansSeveralDataFrames() async throws {
        let body = String(repeating: "abcdefghij", count: 2_000) // 20 KB
        let result = try await send("/echo", method: "POST", body: Data(body.utf8),
                                    headers: ["Content-Type": "text/plain"])

        XCTAssertEqual(200, result.status)
        XCTAssertEqual(body.count, result.body.count)
        XCTAssertEqual(body, String(decoding: result.body, as: UTF8.self))
    }

    /// The origin's status and body reach the caller; the pair is not burned on a 404.
    func testAnOriginErrorIsDeliveredRatherThanTreatedAsAFailure() async throws {
        let result = try await send("/nope/not-a-route")
        XCTAssertEqual(404, result.status)
    }

    // MARK: Recovery

    /// The status of one GET on `relay`, which keeps its session between calls.
    private func status(_ relay: Relay, _ route: String = "/echo") async throws -> Int {
        var status = -1
        for try await event in relay.request(with: URLRequest(url: URL(string: origin + route)!)) {
            if case .response(let http) = event { status = http.statusCode }
        }
        return status
    }

    /// A relay that no longer accepts this session's token answers 475, whose registry action
    /// is a full repair. The request that met it fails -- it is never resent -- but the client
    /// re-authenticates and pairs again, so the next request works.
    ///
    /// Before frame version 2 recovery was keyed on 559...569, which this relay never sends:
    /// the 475 surfaced, every replacement pair was refused, and the client stayed broken.
    func testAForgottenSessionIsRepairedAndTheNextRequestWorks() async throws {
        let relay = try await Relay()
        let first = try await status(relay)
        XCTAssertEqual(200, first)

        try await relay.corruptSessionTokenForTesting(relayServerUrlString: origin)
        do {
            _ = try await status(relay)
            XCTFail("a request with a token the relay rejects must fail")
        } catch RelayClientError.fullRepairSuccess(let code) {
            XCTAssertEqual(475, code)
        }

        let afterRepair = try await status(relay)
        XCTAssertEqual(200, afterRepair, "the repaired session must carry the next request")
    }

    // MARK: Freshness

    /// After a sleep longer than the relay's session timeout the relay has reaped every pair,
    /// and each would fail one request with 470. The client notices first, hands the old pairs
    /// back, and pairs a new set under the same client id, so the next request just works.
    func testAPoolOlderThanTheSessionTimeoutIsReplacedUnderTheSameClientId() async throws {
        let relay = try await Relay()
        let first = try await status(relay)
        XCTAssertEqual(200, first)
        let beforeSession = try await relay.sessionForTesting(relayServerUrlString: origin)
        let before = try XCTUnwrap(beforeSession)

        try await relay.backdatePoolRefreshForTesting(relayServerUrlString: origin, by: .seconds(3 * 3600))
        let afterSleep = try await status(relay)
        XCTAssertEqual(200, afterSleep, "the request after the sleep must work")

        let afterSession = try await relay.sessionForTesting(relayServerUrlString: origin)
        let after = try XCTUnwrap(afterSession)
        XCTAssertEqual(before.token?.clientIdHex, after.token?.clientIdHex, "the client id survives")
        XCTAssertFalse(after.pairIds.subtracting(before.pairIds).isEmpty, "fresh pairs were made")
        XCTAssertTrue(after.pairIds.isDisjoint(with: before.pairIds),
                      "every idle pair the relay reaped was handed back and replaced")
    }

    /// Section 10: a refresh presents the token to auth, and the relay answers with the same
    /// client id and a newer issued-at. The pool is untouched and carries on.
    func testATokenRefreshKeepsTheClientIdAndThePool() async throws {
        let relay = try await Relay()
        let first = try await status(relay)
        XCTAssertEqual(200, first)
        let beforeSession = try await relay.sessionForTesting(relayServerUrlString: origin)
        let before = try XCTUnwrap(beforeSession)
        try await Task.sleep(nanoseconds: 1_100_000_000) // so issuedAt can move

        try await relay.forceTokenRefreshForTesting(relayServerUrlString: origin)

        let afterSession = try await relay.sessionForTesting(relayServerUrlString: origin)
        let after = try XCTUnwrap(afterSession)
        XCTAssertEqual(before.token?.clientIdHex, after.token?.clientIdHex)
        XCTAssertGreaterThan(try XCTUnwrap(after.token?.issuedAt), try XCTUnwrap(before.token?.issuedAt))
        XCTAssertEqual(before.pairIds, after.pairIds, "a refresh must not re-pair")
        let next = try await status(relay)
        XCTAssertEqual(200, next)
    }

    // MARK: The path as sent

    /// The path reaches the origin exactly as the caller wrote it. `URL.path` dropped a
    /// trailing slash, so `/echo/` -- a 404 at this origin -- arrived as `/echo` and answered
    /// 200: the relay quietly changed which resource was asked for.
    func testATrailingSlashReachesTheOrigin() async throws {
        let result = try await send("/echo/")
        XCTAssertEqual(404, result.status, "the origin serves /echo, not /echo/")
    }
}
