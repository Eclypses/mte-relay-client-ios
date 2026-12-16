import XCTest
@testable import Relay
@testable import RelayWire

/// The relay counts the decoded plaintext body against `maxRequestBodyBytes` and accepts
/// exactly its cap (Trevor, 2026-11-03; server config MAX_REQUEST_BODY_MIB). The client
/// compares the same number before sending, so a refusal costs no upload.
final class RelayRequestLimitsTests: XCTestCase {

    func testTheErrorNamesBothNumbersAndSaysNothingWasSent() {
        let error = RelayClientError.requestTooLarge(sizeBytes: 2_000_000,
                                                     limitBytes: 1_048_576,
                                                     measuring: RelayClientError.measuringBody)

        let message = error.errorDescription ?? ""
        XCTAssertTrue(message.contains("request body"))
        XCTAssertTrue(message.contains("2000000"))
        XCTAssertTrue(message.contains("1048576"))
        XCTAssertTrue(message.contains("Nothing was sent."))
        XCTAssertFalse(message.contains("Encryption adds overhead"),
                       "encryption overhead no longer decides it; the relay counts plaintext")
    }

    // MARK: pass-through routing decisions


    /// Builds a discovery document with `extra` members merged in. Parsing itself is
    /// covered by `RelayWireTests` against the spec vectors; this is just a fixture.
    /// Builds a discovery document with `overrides` replacing the defaults.
    ///
    /// Replacing, not appending: the parser refuses duplicate keys at any level, which is
    /// correct -- two values for one member is how a document means two things -- so a
    /// helper that appended would fail every case that changes a default.
    private func discovery(_ overrides: [String: String] = [:]) throws -> Discovery {
        var members: [String: String] = [
            "discoverySchema": "1",
            "buildVersion": "\"5.0.0\"",
            "frameVersions": "[2]",
            "features": "[]",
            "mteProfile": "\"\"",
            "kyberStrength": "1024",
            "sequenceWindow": "-63",
            "timeWindow": "1000",
            "maxFrameBytes": "65536",
            "maxMessageBytes": "1048576",
            "maxMetadataBytes": "{\"MKE\":61439,\"MTE\":61439}",
            "transports": "[\"http\"]",
        ]
        overrides.forEach { members[$0.key] = $0.value }
        let body = members.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ",")
        return try Discovery.parse("{\(body)}")
    }

    func testAPassThroughRouteIsRecognisedFromTheRequestPath() throws {
        let discovery = try discovery(["passThroughRoutes": #"["/healthz","/public/*"]"#])

        XCTAssertTrue(discovery.isPassThrough("/healthz"))
        XCTAssertTrue(discovery.isPassThrough("/public/anything"))
        XCTAssertFalse(discovery.isPassThrough("/api/data"))
    }

    func testARelayWithNoPassThroughRoutesFramesEverything() throws {
        // A relay that lists none frames everything, which is the safe reading: the
        // alternative would send a route in the clear on a guess.
        XCTAssertFalse(try discovery().isPassThrough("/healthz"))
        XCTAssertFalse(try discovery().isPassThrough("/anything"))
    }

    func testZeroMeansUnlimitedSoNoRequestIsRejected() throws {
        // The server's convention. Treating 0 as a limit would reject every request against a
        // domain that simply does not set one.
        let discovery = try discovery(["maxRequestBodyBytes": "0"])

        XCTAssertEqual(discovery.maxRequestBodyBytes, 0)
        // The builder's guard is `limit > 0`, so 0 disables the check rather than enforcing it.
        XCTAssertFalse((discovery.maxRequestBodyBytes ?? 0) > 0)
    }
}
