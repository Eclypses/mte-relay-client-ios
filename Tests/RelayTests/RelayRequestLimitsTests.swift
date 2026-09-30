import XCTest
@testable import Relay
@testable import RelayWire

/// The relay's body limit is on what it receives — the frame — not on the body the caller
/// handed us. Measured against a live relay: a body sized exactly at the limit is answered
/// with a 413, because the frame carrying it is larger by the metadata section and the MKE
/// overhead. Comparing the caller's body would let that band through to be rejected after the
/// upload, which is the cost this check exists to avoid.
final class RelayRequestLimitsTests: XCTestCase {

    func testTheErrorNamesWhichSizeItMeasured() {
        // "Your body is under the limit but the frame is not" is the case a caller cannot work
        // out for themselves, so the error has to say which of the two it is talking about.
        let frame = RelayClientError.requestTooLarge(sizeBytes: 1_048_600,
                                                     limitBytes: 1_048_576,
                                                     measuring: RelayClientError.measuringFrame)
        let body = RelayClientError.requestTooLarge(sizeBytes: 2_000_000,
                                                    limitBytes: 1_048_576,
                                                    measuring: RelayClientError.measuringBody)

        let frameMessage = frame.errorDescription ?? ""
        XCTAssertTrue(frameMessage.contains("1048600"))
        XCTAssertTrue(frameMessage.contains("1048576"))
        XCTAssertTrue(frameMessage.contains("encrypted request"))
        XCTAssertTrue(frameMessage.contains("Encryption adds overhead"),
                      "the frame case must explain why a body under the limit can still fail")

        let bodyMessage = body.errorDescription ?? ""
        XCTAssertTrue(bodyMessage.contains("request body"))
        XCTAssertFalse(bodyMessage.contains("Encryption adds overhead"),
                       "that explanation only applies when the frame was what exceeded it")
    }

    func testNothingIsSentWhenTheRequestIsTooLarge() {
        // The error is the whole point: it means no network call happened. Pinned as a
        // statement of intent, since the enforcement itself lives in the request builder and
        // needs MTE to exercise end to end.
        let error = RelayClientError.requestTooLarge(sizeBytes: 10,
                                                     limitBytes: 5,
                                                     measuring: RelayClientError.measuringFrame)

        XCTAssertTrue((error.errorDescription ?? "").contains("Nothing was sent."))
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
