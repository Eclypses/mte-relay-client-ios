import XCTest
@testable import Relay

final class HeaderExtensionsAndThroughputTests: XCTestCase {
    func testBase64RoundTripAndDataBytesVariants() {
        XCTAssertEqual(TestFixtures.emptyTextPayload.toBase64().fromBase64(), TestFixtures.emptyTextPayload)
        XCTAssertEqual(TestFixtures.smallTextPayload.toBase64().fromBase64(), TestFixtures.smallTextPayload)
        XCTAssertEqual(TestFixtures.largeTextPayload.toBase64().fromBase64(), TestFixtures.largeTextPayload)

        XCTAssertEqual(TestFixtures.smallBinaryPayload.bytes, [0, 1, 2, 3, 4])
        XCTAssertEqual(TestFixtures.emptyBinaryPayload.bytes, [])
    }

    /// Base64 round-trips across the full spread of fixture payloads, empty to large,
    /// text and binary. This used to also exercise the V4 comma-separated `x-mte-relay`
    /// header codec, which is gone: v5 carries those fields in the binary frame.
    func testRapidLoopAndBurstSerializationMixedPayloads() {
        let payloads = [
            TestFixtures.emptyTextPayload,
            TestFixtures.smallTextPayload,
            TestFixtures.largeTextPayload,
            String(decoding: TestFixtures.smallBinaryPayload, as: UTF8.self),
            String(decoding: TestFixtures.largeBinaryPayload.prefix(1024), as: UTF8.self)
        ]

        for iteration in 0..<500 {
            let payload = payloads[iteration % payloads.count]
            let encoded = payload.toBase64()
            let decoded = encoded.fromBase64()
            XCTAssertEqual(decoded, payload)

        }
    }
}
