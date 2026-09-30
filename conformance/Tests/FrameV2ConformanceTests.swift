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
}
