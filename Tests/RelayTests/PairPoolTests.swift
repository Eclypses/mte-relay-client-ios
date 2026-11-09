import XCTest
@testable import Relay
@testable import RelayWire

final class PairPoolTests: XCTestCase {
    private func makeLicensedPool(settings: RelayHostSettings) async throws -> PairPool {
        _ = try await Relay(httpClient: NoopRelayHTTPClient())
        return PairPool(settings: settings)
    }

    func testInventorySignalsRefillWhenAvailableDropsBelowMinPairs() async throws {
        var pool = try await makeLicensedPool(settings: RelayHostSettings(minPairs: 1,
                                                                         basePairs: 2,
                                                                         maxPairs: 4))

        try pool.createNew(count: 2)
        _ = try pool.getNextAvailablePair()

        XCTAssertEqual(pool.inventory(), PairPoolInventory(availableCount: 1,
                                                           inUseCount: 1,
                                                           totalCount: 2))
        XCTAssertFalse(pool.shouldTriggerRefill())

        _ = try pool.getNextAvailablePair()

        XCTAssertEqual(pool.inventory(), PairPoolInventory(availableCount: 0,
                                                           inUseCount: 2,
                                                           totalCount: 2))
        XCTAssertTrue(pool.shouldTriggerRefill())
    }

    func testMoveToAvailableRetainsBurstCapacityByDefault() async throws {
        var pool = try await makeLicensedPool(settings: RelayHostSettings(minPairs: 1,
                                                                         basePairs: 2,
                                                                         maxPairs: 4))

        try pool.createNew(count: 2)
        let (firstPair, _) = try XCTUnwrap(try pool.getNextAvailablePair())
        let (secondPair, _) = try XCTUnwrap(try pool.getNextAvailablePair())
        let (thirdPair, wasCreated) = try XCTUnwrap(try pool.getNextAvailablePair())

        XCTAssertTrue(wasCreated)

        XCTAssertEqual(pool.moveToAvailable(pairId: firstPair.pairId.text), .returnedToAvailable)
        XCTAssertEqual(pool.moveToAvailable(pairId: secondPair.pairId.text), .returnedToAvailable)
        XCTAssertEqual(pool.moveToAvailable(pairId: thirdPair.pairId.text), .returnedToAvailable)
        XCTAssertEqual(pool.inventory(), PairPoolInventory(availableCount: 3,
                                                           inUseCount: 0,
                                                           totalCount: 3))
    }

    /// A pool that has grown to exactly maxPairs keeps every pair it returns. The count
    /// includes the pair coming back, so treating "at" capacity as "over" discarded a pair on
    /// every release once the pool reached its cap -- shrinking it as soon as it was busy.
    func testReturningAPairToAPoolAtExactlyMaxPairsKeepsIt() async throws {
        var pool = try await makeLicensedPool(settings: RelayHostSettings(minPairs: 1,
                                                                         basePairs: 2,
                                                                         maxPairs: 3))

        try pool.createNew(count: 2)
        _ = try XCTUnwrap(try pool.getNextAvailablePair())
        _ = try XCTUnwrap(try pool.getNextAvailablePair())
        let (thirdPair, wasCreated) = try XCTUnwrap(try pool.getNextAvailablePair())

        XCTAssertTrue(wasCreated)
        XCTAssertEqual(pool.moveToAvailable(pairId: thirdPair.pairId.text,
                                            discardIfPoolIsAtCapacity: true),
                       .returnedToAvailable)
        XCTAssertEqual(pool.inventory().totalCount, 3)
    }

    /// Over the cap -- a background refill that raced an on-demand pairing -- the returned
    /// pair is the one let go.
    func testReturningAPairToAPoolOverMaxPairsDiscardsIt() async throws {
        var pool = try await makeLicensedPool(settings: RelayHostSettings(minPairs: 1,
                                                                         basePairs: 2,
                                                                         maxPairs: 2))

        try pool.createNew(count: 2)
        let (first, _) = try XCTUnwrap(try pool.getNextAvailablePair())
        pool.insertIntoInUse(try Pair(sequenceWindow: -63, timeWindow: 1000, host: "relay.invalid"))

        XCTAssertEqual(pool.moveToAvailable(pairId: first.pairId.text,
                                            discardIfPoolIsAtCapacity: true),
                       .discardedExcessCapacity)
        XCTAssertEqual(pool.inventory().totalCount, 2)
    }

    func testRefillPairCountTargetsMinPairsWithinMaxHeadroom() async throws {
        var pool = try await makeLicensedPool(settings: RelayHostSettings(minPairs: 2,
                                                                         basePairs: 4,
                                                                         maxPairs: 5))

        try pool.createNew(count: 3)
        _ = try XCTUnwrap(try pool.getNextAvailablePair())
        _ = try XCTUnwrap(try pool.getNextAvailablePair())

        XCTAssertEqual(pool.inventory(), PairPoolInventory(availableCount: 1,
                                                           inUseCount: 2,
                                                           totalCount: 3))
        XCTAssertEqual(pool.refillPairCount(), 1)
    }

    func testRefillPairCountRespectsMaxHeadroom() async throws {
        var pool = try await makeLicensedPool(settings: RelayHostSettings(minPairs: 2,
                                                                         basePairs: 4,
                                                                         maxPairs: 4))

        try pool.createNew(count: 4)
        _ = try XCTUnwrap(try pool.getNextAvailablePair())

        XCTAssertEqual(pool.inventory(), PairPoolInventory(availableCount: 3,
                                                           inUseCount: 1,
                                                           totalCount: 4))
        XCTAssertEqual(pool.refillPairCount(), 0)
    }

    func testGetNextAvailablePairReturnsNilWhenPoolIsAtMaxAndNoPairsAreAvailable() async throws {
        var pool = try await makeLicensedPool(settings: RelayHostSettings(minPairs: 1,
                                                                         basePairs: 2,
                                                                         maxPairs: 2,
                                                                         acquisitionWaitTime: 0))

        try pool.createNew(count: 2)
        _ = try pool.getNextAvailablePair()
        _ = try pool.getNextAvailablePair()

        let saturatedAcquire = try pool.getNextAvailablePair()

        XCTAssertNil(saturatedAcquire)
        XCTAssertEqual(pool.inventory(), PairPoolInventory(availableCount: 0,
                                                           inUseCount: 2,
                                                           totalCount: 2))
    }

    func testRemoveAvailablePairsPreservesInUsePairs() async throws {
        var pool = try await makeLicensedPool(settings: RelayHostSettings(minPairs: 1,
                                                                         basePairs: 3,
                                                                         maxPairs: 5))

        try pool.createNew(count: 3)
        _ = try XCTUnwrap(try pool.getNextAvailablePair())

        let removedCount = pool.removeAvailablePairs().count

        XCTAssertEqual(removedCount, 2)
        XCTAssertEqual(pool.inventory(), PairPoolInventory(availableCount: 0,
                                                           inUseCount: 1,
                                                           totalCount: 1))
    }
}