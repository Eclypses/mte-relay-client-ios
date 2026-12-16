import XCTest
@testable import Relay
@testable import RelayWire

final class ModelAndFixtureTests: XCTestCase {
    func testPairingModelsCodableRoundTrip() throws {
        let request = PairingRequest(
            pairId: "pair-01",
            encoderPublicKey: "enc-pub",
            encoderPersonalizationStr: "enc-pers",
            decoderPublicKey: "dec-pub",
            decoderPersonalizationStr: "dec-pers",
            // New in frame v2 and all three refused rather than ignored: the relay checks
            // the frame version per item, the profile settings, and the Kyber strength
            // before it does any Kyber work.
            mteProfile: "mte/4.2.1;kyber=1024",
            kyberStrength: 1024,
            frameVersion: Metadata.frameVersion
        )
        let requestDecoded = try JSONDecoder().decode(PairingRequest.self, from: JSONEncoder().encode(request))
        XCTAssertEqual(requestDecoded.pairId, "pair-01")

        let response = PairingResponse(
            pairId: "pair-01",
            encoderSecret: "es",
            encoderNonce: "en",
            decoderSecret: "ds",
            decoderNonce: "dn"
        )
        let responseDecoded = try JSONDecoder().decode(PairingResponse.self, from: JSONEncoder().encode(response))
        XCTAssertEqual(responseDecoded.decoderNonce, "dn")
    }

    func testInternalConnectionModelCarriesRequestHeaders() {
        // The model used to be Codable and carry an always-empty RelayHeaders, and the test
        // here round-tripped it through JSON — which it is never subjected to; it describes a
        // request about to be made. What matters now is that it carries the headers the
        // control plane puts on the wire, which is how the routing token reaches the relay.
        let model = InternalConnectionModel(
            url: TestFixtures.endpoint,
            method: RelayMethod.POST,
            route: TestFixtures.pairingRoute,
            payload: TestFixtures.smallBinaryPayload,
            contentType: "application/octet-stream",
            requestHeaders: [Discovery.routeHeader: "abc123"]
        )

        XCTAssertEqual(model.url, TestFixtures.endpoint)
        XCTAssertEqual(model.payload, TestFixtures.smallBinaryPayload)
        XCTAssertEqual(model.requestHeaders[Discovery.routeHeader], "abc123")
    }

    func testInternalConnectionModelDefaultsToNoRequestHeaders() {
        let model = InternalConnectionModel(
            url: TestFixtures.endpoint,
            method: RelayMethod.GET,
            route: TestFixtures.pairingRoute,
            payload: nil,
            contentType: "application/json"
        )

        XCTAssertTrue(model.requestHeaders.isEmpty,
                      "a relay that minted no token must not be sent one")
    }

    func testEncodeDecodeResultDefaultsAndMutation() {
        let encode = EncodeResult()
        encode.pairId = "pair-a"
        encode.encodedStr = "encoded"
        encode.encodedBytes = [1, 2, 3]

        XCTAssertEqual(encode.pairId, "pair-a")
        XCTAssertEqual(encode.encodedStr, "encoded")
        XCTAssertEqual(encode.encodedBytes, [1, 2, 3])

        let decode = DecodeResult()
        XCTAssertEqual(decode.pairId, "")
        XCTAssertEqual(decode.decodedStr, "")
        XCTAssertEqual(decode.decodedBytes, [])
    }

    func testFixturesContainRequiredVariants() {
        XCTAssertEqual(TestFixtures.verificationRoute, Discovery.endpoint)
        XCTAssertEqual(TestFixtures.pairingRoute, Discovery.pairEndpoint)
        XCTAssertTrue(TestFixtures.emptyTextPayload.isEmpty)
        XCTAssertFalse(TestFixtures.smallTextPayload.isEmpty)
        XCTAssertGreaterThan(TestFixtures.largeTextPayload.count, TestFixtures.smallTextPayload.count)
        XCTAssertEqual(TestFixtures.emptyBinaryPayload.count, 0)
        XCTAssertGreaterThan(TestFixtures.largeBinaryPayload.count, TestFixtures.smallBinaryPayload.count)
        XCTAssertFalse(TestFixtures.fixtureErrors.isEmpty)
    }
}
