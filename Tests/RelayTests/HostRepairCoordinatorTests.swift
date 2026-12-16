import XCTest
@testable import Relay

final class HostRepairCoordinatorTests: XCTestCase {
    private let coordinator = HostRepairCoordinator()

    private func response(_ status: Int, relayError: String? = nil) -> HTTPURLResponse {
        var headers: [String: String] = [:]
        if let relayError { headers["X-MTE-Relay-Error"] = relayError }
        return HTTPURLResponse(url: URL(string: "https://relay.example.com/api")!,
                               statusCode: status,
                               httpVersion: nil,
                               headerFields: headers)!
    }

    func testNoRefusalWithoutTheRelayErrorHeader() {
        XCTAssertNil(coordinator.refusal(in: response(200)))
        XCTAssertNil(coordinator.refusal(in: response(404)))
        // A proxy in front of the relay: nothing is known about the pair.
        XCTAssertNil(coordinator.refusal(in: response(413)))
        XCTAssertNil(coordinator.refusal(in: nil))
    }

    /// Without the header the reason is unknown, and the registry's rule is the code's default
    /// action, as Android applies it. Only defaults that act on the pool count: a surfaced
    /// code is left exactly as before.
    func testWithoutTheHeaderACodesDefaultStillActsOnThePool() {
        XCTAssertEqual(coordinator.refusal(in: response(470))?.disposition, .perPairReplacement)
        XCTAssertEqual(coordinator.refusal(in: response(475))?.disposition, .fullRepair)
        XCTAssertEqual(coordinator.refusal(in: response(488))?.disposition, .transientBackoff)
        XCTAssertNil(coordinator.refusal(in: response(502)))
        XCTAssertNil(coordinator.refusal(in: response(503)))
    }

    func testIgnoresTheHeaderOnASuccess() {
        XCTAssertNil(coordinator.refusal(in: response(200, relayError: "470 pair_not_found")))
    }

    func testThePreviousGenerationsStatusesAreNotRefusals() {
        // 559...569 carried recovery before frame version 2; a v2 relay never sends them.
        XCTAssertNil(coordinator.refusal(in: response(564)))
    }

    func testReplacePairReasons() {
        for header in ["470 pair_not_found", "473 decode_failed", "477 eof_before_end",
                       "486 pair_busy", "503 state_store_write_failed"] {
            XCTAssertEqual(coordinator.refusal(in: response(Int(header.prefix(3))!, relayError: header))?.disposition,
                           .perPairReplacement, header)
        }
    }

    func testFullRepairIsKeyedOnTheReason() {
        let forgotten = coordinator.refusal(in: response(475, relayError: "475 invalid_client_id"))
        XCTAssertEqual(forgotten, RelayRefusal(code: 475, reason: "invalid_client_id", disposition: .fullRepair))
        // Same status, opposite action: retrying auth cannot fix a revoked key.
        XCTAssertEqual(coordinator.refusal(in: response(475, relayError: "475 unknown_key"))?.disposition,
                       .surfaceOnly)
    }

    func testBackOffReasons() {
        XCTAssertEqual(coordinator.refusal(in: response(476, relayError: "476 pool_exhausted"))?.disposition,
                       .transientBackoff)
    }

    func testSurfaceReasonsLeaveThePairAlone() {
        let tooLarge = coordinator.refusal(in: response(481, relayError: "481 body_too_large"))
        XCTAssertEqual(tooLarge, RelayRefusal(code: 481, reason: "body_too_large", disposition: .surfaceOnly))
        XCTAssertEqual(coordinator.refusal(in: response(477, relayError: "477 invalid_frame"))?.disposition,
                       .surfaceOnly)
    }

    func testOnlyARelayRejectionLeavesThePairIntact() {
        XCTAssertTrue(Host.leavesPairIntact(nil))
        XCTAssertTrue(Host.leavesPairIntact(RelayClientError.relayRejectedRequest(statusCode: 413)))
        XCTAssertFalse(Host.leavesPairIntact(RelayClientError.decodingFailed))
        XCTAssertFalse(Host.leavesPairIntact(RelayClientError.networkFailure))
    }
}
