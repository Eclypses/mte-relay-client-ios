import XCTest
@testable import Relay

/// The header partition is a security boundary: whatever lands in `plaintext` is
/// readable by anything between the client and the relay. These cases pin the rules
/// that decide which side a header falls on.
final class RelayHeaderPartitionTests: XCTestCase {

    private let headers = [
        "Content-Type": "application/json",
        "Authorization": "Bearer secret-token",
        "traceparent": "00-trace-id-01",
        "X-Tenant-Id": "acme",
    ]


    /// Resolve-then-split, the same two steps the request builder performs.
    private func split(_ headers: [String: String], _ unencrypted: [String]?) throws
        -> RelayHeaderPartition {
        RelayHeaderPolicy.split(headers: headers,
                                policy: try RelayHeaderPolicy.resolve(unencrypted))
    }

    private func assertRejects(_ list: [String],
                               _ reason: String,
                               file: StaticString = #filePath,
                               line: UInt = #line) {
        XCTAssertThrowsError(try RelayHeaderPolicy.resolve(list), reason, file: file, line: line)
    }

    // MARK: - The default

    func testNilListEncryptsEverything() throws {
        let p = try split(headers, nil)

        XCTAssertTrue(p.plaintext.isEmpty, "nothing may be exposed unless the caller asked")
        XCTAssertEqual(p.encrypted["Authorization"], "Bearer secret-token")
        XCTAssertEqual(p.encrypted["traceparent"], "00-trace-id-01")
        XCTAssertEqual(p.encrypted["X-Tenant-Id"], "acme")
    }

    /// Empty and nil must be indistinguishable. If they ever diverge, whether a header
    /// is encrypted starts depending on how a caller spelled "no options".
    func testEmptyListBehavesExactlyLikeNil() throws {
        let withNil = try split(headers, nil)
        let withEmpty = try split(headers, [])

        XCTAssertEqual(withNil.encrypted, withEmpty.encrypted)
        XCTAssertEqual(withNil.plaintext, withEmpty.plaintext)
        XCTAssertTrue(withEmpty.plaintext.isEmpty)
    }

    // MARK: - Opting a header out

    func testNamedHeaderTravelsInTheClearAndOnlyThatOne() throws {
        let p = try split(headers, ["traceparent"])

        XCTAssertEqual(p.plaintext, ["traceparent": "00-trace-id-01"])
        XCTAssertNil(p.encrypted["traceparent"])
        XCTAssertEqual(p.encrypted["Authorization"], "Bearer secret-token",
                       "an unnamed header must stay encrypted")
    }

    /// Header names are case-insensitive and HTTP/2 lowercases them on the wire. An
    /// exact-match comparison would silently encrypt a header the caller asked to expose,
    /// and the gateway that needed to read it would simply never see it.
    func testMatchingIsCaseInsensitive() throws {
        let p = try split(headers, ["TRACEPARENT"])

        XCTAssertEqual(p.plaintext["traceparent"], "00-trace-id-01")
        XCTAssertNil(p.encrypted["traceparent"])
    }

    /// Naming a header the request does not carry is a no-op, not an error.
    func testNamingAnAbsentHeaderChangesNothing() throws {
        let p = try split(headers, ["X-Not-Present"])

        XCTAssertTrue(p.plaintext.isEmpty)
        XCTAssertEqual(p.encrypted.count, headers.count)
    }

    // MARK: - Headers the frame owns

    /// The origin's body is rebuilt by the relay from the decrypted frame, so its length
    /// is that body's length. Copying the caller's value onto a hop carrying a much larger
    /// frame would declare a length that does not match the bytes on the wire.
    func testContentLengthIsNotForwardedOnEitherChannel() throws {
        let p = try split(["Content-Length": "42",
                                                      "Authorization": "Bearer t"], nil)

        XCTAssertNil(p.plaintext["Content-Length"])
        XCTAssertNil(p.encrypted["Content-Length"])
        XCTAssertEqual(p.encrypted["Authorization"], "Bearer t")
    }

    // MARK: - Connection-scoped headers

    func testConnectionScopedHeadersNeverReachEitherChannel() throws {
        let hopByHop = [
            "Connection": "keep-alive",
            "Keep-Alive": "timeout=5",
            "TE": "trailers",
            "Trailer": "Expires",
            "Transfer-Encoding": "chunked",
            "Upgrade": "websocket",
            "Proxy-Authorization": "Basic abc",
        ]
        let p = try split(hopByHop.merging(["X-Keep": "yes"]) { a, _ in a }, nil)

        for name in hopByHop.keys {
            XCTAssertNil(p.plaintext[name], "\(name) must not be copied onto the relay hop")
            XCTAssertNil(p.encrypted[name], "\(name) describes one hop, not the message")
        }
        XCTAssertEqual(p.encrypted["X-Keep"], "yes", "ordinary headers are unaffected")
    }

    // MARK: - The wildcard

    /// `["*"]` is the agreed way to say "encrypt nothing" — one list covers the whole
    /// spectrum rather than a separate on/off switch that could disagree with it.
    func testWildcardLeavesEveryEligibleHeaderInTheClear() throws {
        let p = try split(headers, ["*"])

        XCTAssertEqual(p.plaintext["Authorization"], "Bearer secret-token")
        XCTAssertEqual(p.plaintext["traceparent"], "00-trace-id-01")
        XCTAssertEqual(p.plaintext["X-Tenant-Id"], "acme")
    }

    /// The wildcard cannot hand the relay hop a second Content-Type. "Encrypt nothing"
    /// still excepts the headers the frame owns.
    func testWildcardStillCannotExposeFrameOwnedHeaders() throws {
        let p = try split(headers, ["*"])

        XCTAssertNil(p.plaintext["Content-Type"])
        XCTAssertEqual(p.encrypted["Content-Type"], "application/json")
    }

    // MARK: - Host and Connection-listed names

    /// The relay replaces Host for the origin request. Exposing the caller's would also
    /// aim the relay hop itself at the wrong vhost.
    func testHostIsNeverExposedEvenUnderWildcard() throws {
        let p = try split(["Host": "api.origin.example"], ["*"])

        XCTAssertNil(p.plaintext["Host"])
        XCTAssertEqual(p.encrypted["Host"], "api.origin.example")
    }

    /// RFC 7230 §6.1: names listed in a Connection value are connection-scoped for that
    /// message, so the hop-by-hop set is per-request rather than a fixed list.
    func testNamesListedInConnectionAreTreatedAsHopByHop() throws {
        let p = try split(["Connection": "X-Custom-Hop, close",
                      "X-Custom-Hop": "internal",
                      "X-Keep": "yes"], nil)

        XCTAssertNil(p.encrypted["X-Custom-Hop"], "named in Connection, so scoped to one hop")
        XCTAssertNil(p.plaintext["X-Custom-Hop"])
        XCTAssertEqual(p.encrypted["X-Keep"], "yes")
    }

    func testProxyConnectionIsTreatedAsHopByHop() throws {
        let p = try split(["Proxy-Connection": "keep-alive",
                                                      "X-Keep": "yes"], nil)

        XCTAssertNil(p.encrypted["Proxy-Connection"])
        XCTAssertNil(p.plaintext["Proxy-Connection"])
        XCTAssertEqual(p.encrypted["X-Keep"], "yes")
    }

    // MARK: - Validation

    /// A list is a security instruction. Silently dropping an entry leaves the caller
    /// believing a header is exposed for a gateway to read when it is not.
    func testReservedNamesAreRejectedRatherThanIgnored() {
        assertRejects(["content-type"], "content-type is always encrypted")
        assertRejects(["Content-Length"], "content-length never reaches the origin from here")
        assertRejects(["host"], "a plain Host would misroute the relay hop")
        assertRejects(["x-mte-relay-route"], "the relay owns its routing token")
        assertRejects(["X-MTE-Relay-Client"], "a plain one would cost the caller cookie forwarding")
    }

    /// The same names are reserved on both platforms. Android reserved x-mte-relay-client
    /// while iOS did not, so an iOS caller could expose it and lose cookie forwarding.
    func testReservedSetMatchesAndroid() {
        XCTAssertEqual(RelayHeaderPolicy.reserved,
                       ["content-type", "content-length", "host", "x-mte-relay-route",
                        "x-mte-relay-client"])
    }

    func testWildcardMustBeTheOnlyEntry() {
        assertRejects(["*", "x-request-id"], "a wildcard alongside names is ambiguous")
    }

    /// De-duplicated first, so a repeated wildcard is still a lone wildcard.
    func testRepeatedWildcardIsStillValid() throws {
        let policy = try RelayHeaderPolicy.resolve(["*", "*"])
        XCTAssertTrue(policy.all)
    }

    func testEmptyAndWhitespaceOnlyNamesAreRejected() {
        assertRejects([""], "an empty name cannot match anything")
        assertRejects(["   "], "whitespace trims to empty")
    }

    func testInvalidHeaderNameCharactersAreRejected() {
        assertRejects(["x request id"], "space is not a token character")
        assertRejects(["x-request-id:"], "colon is not part of the name")
        assertRejects(["héader"], "non-ASCII is not a token character")
    }

    func testValidNamesResolveLowercased() throws {
        let policy = try RelayHeaderPolicy.resolve(["X-Request-Id", "  TraceParent "])

        XCTAssertFalse(policy.all)
        XCTAssertEqual(policy.names, ["x-request-id", "traceparent"])
    }

    func testNilResolvesToEncryptEverything() throws {
        let policy = try RelayHeaderPolicy.resolve(nil)

        XCTAssertFalse(policy.all)
        XCTAssertTrue(policy.names.isEmpty)
    }

    // MARK: - Applying the plaintext half

    /// Header names arrive from callers and configuration; stray whitespace should not
    /// silently turn an exposure request into an encrypted header with no signal.
    func testRequestedNamesAreTrimmedBeforeMatching() throws {
        let p = try split(headers, ["  traceparent \n"])

        XCTAssertEqual(p.plaintext["traceparent"], "00-trace-id-01")
        XCTAssertNil(p.encrypted["traceparent"])
    }

    /// applyPlaintext must not trust its input. partition already filters these, but the
    /// map crosses a module boundary on RelayStreamingPlan as a bare dictionary.
    func testApplyPlaintextRejectsConnectionScopedHeadersItIsHanded() throws {
        var request = URLRequest(url: URL(string: "https://relay.example.com")!)

        RelayHeaderPolicy.applyPlaintext(["Connection": "keep-alive",
                                          "Transfer-Encoding": "chunked",
                                          "traceparent": "00-trace-id-01"],
                                         to: &request)

        XCTAssertNil(request.value(forHTTPHeaderField: "Connection"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Transfer-Encoding"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "traceparent"), "00-trace-id-01")
    }

    func testApplyPlaintextCannotOverwriteTheFramesOwnHeaders() throws {
        var request = URLRequest(url: URL(string: "https://relay.example.com")!)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        RelayHeaderPolicy.applyPlaintext(["Content-Type": "application/json",
                                          "traceparent": "00-trace-id-01"],
                                         to: &request)

        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream",
                       "the frame's content type must survive")
        XCTAssertEqual(request.value(forHTTPHeaderField: "traceparent"), "00-trace-id-01")
    }
}
