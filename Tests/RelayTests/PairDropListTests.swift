import XCTest
import Mte
@testable import Relay
@testable import RelayWire

/// The accounting that keeps a client under `maxPairsPerClient`.
///
/// Section 11 made the client authoritative: one keep-alive refreshes *every* pair the relay
/// holds for this client and deletes exactly the ones named in `drop`. Nothing is pruned
/// behind a live client's back, which is the guarantee the mechanism exists for -- and the
/// reason the client now owes the relay an accounting for what it discards.
///
/// A client that never names a discarded pair grows its footprint until the relay refuses to
/// pair at all with 490 `pair_limit`. Measured before this existed: roughly forty launches of
/// the demo app, five pairs each, and the client id was unusable until the pairs aged out a
/// day later.
final class PairDropListTests: XCTestCase {

    /// A helper with the MTE licence in place, which `Pair` requires.
    private func helper() async throws -> MteHelper {
        _ = try await Relay(httpClient: NoopRelayHTTPClient())
        return MteHelper(settings: RelayHostSettings())
    }

    private func makePair() throws -> Pair {
        try Pair(sequenceWindow: -63, timeWindow: 1000, transport: .http, host: "relay.invalid")
    }

    /// A pair that can actually encode, built from independently instantiated codecs.
    ///
    /// `Pair`'s own `createEncoderAndDecoder` cannot run offline: it feeds MTE through an
    /// entropy callback that decrypts the relay's half of the Kyber exchange, and without a
    /// relay that peer secret is nil and the callback traps. The state-restoring initialiser
    /// takes saved states instead, and a plain `MteMkeEnc`/`MteMkeDec` produces valid ones.
    private func makeUsablePair() throws -> Pair {
        // Entropy and nonce set directly. In the library these arrive through callbacks that
        // decrypt the relay's half of the Kyber exchange; without them instantiate answers
        // drbg_catastrophic.
        let encoder = try MteMkeEnc()
        var encEntropy = [UInt8](repeating: 0xA5,
                                 count: MteBase.getDrbgsEntropyMinBytes(encoder.getDrbg()))
        encoder.setEntropy(&encEntropy)
        encoder.setNonce(1)
        XCTAssertEqual(mte_status_success, encoder.instantiate("test-pair"))

        let decoder = try MteMkeDec(UInt64(1000), -63)
        var decEntropy = [UInt8](repeating: 0xA5,
                                 count: MteBase.getDrbgsEntropyMinBytes(decoder.getDrbg()))
        decoder.setEntropy(&decEntropy)
        decoder.setNonce(1)
        XCTAssertEqual(mte_status_success, decoder.instantiate("test-pair"))

        return try Pair(pairId: PairId.random(),
                        encoderState: XCTUnwrap(encoder.saveState()),
                        decoderState: XCTUnwrap(decoder.saveState()),
                        sequenceWindow: -63,
                        timeWindow: 1000)
    }

    private func pairId() -> String { PairId.random().text }

    // MARK: Discards become debts

    /// The seam every discard path funnels through, so recording here covers all of them.
    func testDiscardingAPairOwesTheRelayADrop() async throws {
        let mte = try await helper()
        let pair = try makePair()
        mte.registerNewPairedPair(pair)

        mte.discardPair(pairId: pair.pairId.text)

        XCTAssertEqual([pair.pairId.text], mte.pendingDropIds(limit: 10))
    }

    /// A pair the pool never held is not a debt. Naming it would be noise in the relay's log
    /// for no gain, and the relay counts a drop list against `maxPairsPerClient`.
    func testDiscardingAPairTheClientNeverHeldOwesNothing() async throws {
        let mte = try await helper()

        mte.discardPair(pairId: pairId())

        XCTAssertTrue(mte.pendingDropIds(limit: 10).isEmpty)
    }

    func testDiscardingTheWholePoolOwesEveryPair() async throws {
        let mte = try await helper()
        let pairs = try (0..<3).map { _ in try makePair() }
        pairs.forEach { mte.registerNewPairedPair($0) }

        XCTAssertEqual(3, mte.discardAllPairs())

        XCTAssertEqual(Set(pairs.map(\.pairId.text)), Set(mte.pendingDropIds(limit: 10)))
    }

    /// Pairs a previous launch left behind: no pool entry, no MTE state, only a debt. The ids
    /// are all that is persisted, and they exist only to be deleted.
    func testInheritedIdsAreOwedWithoutEverBeingHeld() async throws {
        let mte = try await helper()
        let ids = [pairId(), pairId()]

        mte.oweDrops(ids)

        XCTAssertEqual(Set(ids), Set(mte.pendingDropIds(limit: 10)))
    }

    func testAnInheritedIdIsNotOwedTwice() async throws {
        let mte = try await helper()
        let id = pairId()

        mte.oweDrops([id])
        mte.oweDrops([id])

        XCTAssertEqual([id], mte.pendingDropIds(limit: 10))
    }

    // MARK: A pair that cannot encode

    /// The failure nothing else in the client is watching for.
    ///
    /// Pair replacement keys on relay status codes, and those only arrive once a request
    /// reaches the relay. A local codec failure happens before a byte is sent, so without this
    /// the pair stays in the pool to be handed out and fail the same way -- state is saved
    /// only on success, so nothing about it has changed.
    ///
    /// Testable only since `restoreEncoderState` began throwing instead of trapping. MTE
    /// itself will not refuse: it accepts a zero-filled state of the right length and a
    /// decoder's state in the encoder's slot, encoding cleanly after both. A pair that was
    /// never paired has no state at all, which is the one refusal available -- and is a real
    /// caller mistake rather than a contrivance.
    func testAPairWhoseEncoderRefusesIsDiscardedAndOwed() async throws {
        let mte = try await helper()
        let pair = try makePair()          // built, never paired: no encoder, no state
        mte.registerNewPairedPair(pair)

        do {
            _ = try await mte.encode(pairId: pair.pairId.text, bytes: [1, 2, 3])
            XCTFail("expected the encoder to refuse")
        } catch {
            // Expected, and an error rather than a process abort, which is the point.
        }

        XCTAssertTrue(mte.allPairIds().isEmpty, "the pair must leave the pool")
        XCTAssertEqual([pair.pairId.text], mte.pendingDropIds(limit: 10),
                       "and the relay is owed a drop for it")
    }

    /// A pair that encodes cleanly stays exactly where it was.
    func testASuccessfulEncodeKeepsThePairAndOwesNothing() async throws {
        let mte = try await helper()
        let pair = try makeUsablePair()
        mte.registerNewPairedPair(pair)

        _ = try await mte.encode(pairId: pair.pairId.text, bytes: [1, 2, 3])

        XCTAssertEqual([pair.pairId.text], mte.allPairIds())
        XCTAssertTrue(mte.pendingDropIds(limit: 10).isEmpty)
    }

    // MARK: Pool edges

    /// A pair let go because the pool is over maxPairs still exists on the relay, which keeps
    /// refreshing it and counts it against maxPairsPerClient until it is named.
    func testAPairDiscardedForExcessCapacityIsOwed() async throws {
        _ = try await Relay(httpClient: NoopRelayHTTPClient())
        let mte = MteHelper(settings: RelayHostSettings(minPairs: 1, basePairs: 1, maxPairs: 1))
        let first = try makePair()
        let second = try makePair()
        mte.registerNewPairedPair(first)
        mte.registerNewPairedPair(second)

        mte.releasePair(pairId: first.pairId.text, discardIfPoolIsAtCapacity: true)

        XCTAssertEqual([first.pairId.text], mte.pendingDropIds(limit: 10))
        XCTAssertEqual([second.pairId.text], mte.allPairIds())
    }

    private final class FailingPairingDelegate: MteHelperDelegate {
        var attempts = 0
        func pairingNeeded(for newPair: Pair) async throws {
            attempts += 1
            throw URLError(.notConnectedToInternet)
        }
        func pairRefillNeeded() {}
    }

    /// An on-demand pair was counted from the moment it was minted, so each failed pairing
    /// left a pair that was never paired holding a place. Three failures with maxPairs 3 and
    /// the pool reported itself exhausted with no usable pair in it.
    func testAFailedOnDemandPairingLeavesNoPairBehind() async throws {
        _ = try await Relay(httpClient: NoopRelayHTTPClient())
        let mte = MteHelper(settings: RelayHostSettings(minPairs: 0,
                                                        basePairs: 0,
                                                        maxPairs: 3,
                                                        acquisitionWaitTime: 0))
        let delegate = FailingPairingDelegate()
        mte.delegate = delegate

        for _ in 0..<4 {
            do {
                _ = try await mte.encode(pairId: nil, bytes: [1])
                XCTFail("pairing cannot succeed")
            } catch let error as URLError {
                XCTAssertEqual(.notConnectedToInternet, error.code,
                               "the pairing failure, never pairCapacityExhausted")
            }
        }

        XCTAssertEqual(4, delegate.attempts)
        XCTAssertEqual(0, mte.pairPoolInventory().totalCount)
        XCTAssertTrue(mte.pendingDropIds(limit: 10).isEmpty, "the relay never had them")
    }

    // MARK: Settling them

    func testOnlyAcknowledgedIdsAreForgotten() async throws {
        let mte = try await helper()
        let sent = pairId()
        let later = pairId()
        mte.oweDrops([sent, later])

        mte.acknowledgeDrops([sent])

        XCTAssertEqual([later], mte.pendingDropIds(limit: 10),
                       "a discard made while the keep-alive was in flight is still owed")
    }

    /// The failure this guards against: clearing the list wholesale on a successful call would
    /// silently lose a pair discarded mid-flight, with nothing left to name it.
    func testADiscardDuringTheCallSurvivesTheAcknowledgement() async throws {
        let mte = try await helper()
        mte.oweDrops([pairId()])
        let sent = mte.pendingDropIds(limit: 10)

        let raced = try makePair()
        mte.registerNewPairedPair(raced)
        mte.discardPair(pairId: raced.pairId.text)

        mte.acknowledgeDrops(sent)

        XCTAssertEqual([raced.pairId.text], mte.pendingDropIds(limit: 10))
    }

    /// The relay refuses a drop list longer than `maxPairsPerClient`, so the tick caps it and
    /// the remainder goes on the next one.
    func testTheListIsCappedAndTheRemainderIsKept() async throws {
        let mte = try await helper()
        let ids = (0..<5).map { _ in pairId() }
        mte.oweDrops(ids)

        XCTAssertEqual(2, mte.pendingDropIds(limit: 2).count)
        XCTAssertEqual(5, mte.pendingDropIds(limit: 99).count, "capping does not discard the rest")
    }

    func testAKeepAliveThatWasNotAcceptedLeavesTheDebtStanding() async throws {
        let mte = try await helper()
        let id = pairId()
        mte.oweDrops([id])

        // Nothing acknowledged, because the relay never answered 200.
        mte.acknowledgeDrops([])

        XCTAssertEqual([id], mte.pendingDropIds(limit: 10))
    }
}
