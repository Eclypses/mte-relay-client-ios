//// The MIT License (MIT)
//
// Copyright (c) Eclypses, Inc.
//
// All rights reserved.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.




import Foundation
import RelayWire

private let logger = PackageLogger.makeLogger(for: PairPool.self)

struct PairPoolInventory: Equatable {
    let availableCount: Int
    let inUseCount: Int
    let totalCount: Int
}

enum PairReturnDisposition: Equatable {
    case returnedToAvailable
    case discardedExcessCapacity
    case pairNotFound
}

struct PairPool {
    private let settings: RelayHostSettings
    private var availablePairs: [(key: String, value: Pair)] = []
    private var inUsePairs: [String: Pair] = [:]

    init(settings: RelayHostSettings = RelayHostSettings()) {
        self.settings = settings
    }

    mutating func refill(with pairs: [String: Pair]) {
        availablePairs = pairs.map { ($0.key, $0.value) }
        inUsePairs.removeAll()
    }

    /// The pairing inputs and the host every pair in this pool is minted with.
    ///
    /// Held because `getNextAvailablePair` can mint one on demand, and a pair built with
    /// different windows from its siblings would fail to decode from its first frame --
    /// with nothing in the error to say it was the odd one out.
    private var sequenceWindow = Discovery.sequenceWindowDefault
    private var timeWindow = UInt64(Discovery.timeWindowDefault)
    private var host: String?

    mutating func configure(sequenceWindow: Int, timeWindow: UInt64, host: String?) {
        self.sequenceWindow = sequenceWindow
        self.timeWindow = timeWindow
        self.host = host
    }

    mutating func createNew(count: Int) throws {
        availablePairs.removeAll()
        inUsePairs.removeAll()
        for _ in 0..<count {
            let pair = try makePair()
            availablePairs.append((key: pair.pairId.text, value: pair))
        }
    }

    private func makePair() throws -> Pair {
        try Pair(sequenceWindow: sequenceWindow, timeWindow: timeWindow, host: host)
    }

    mutating func getNextAvailablePair() throws -> (Pair, Bool)? {
        if !availablePairs.isEmpty {
            let pairTuple = availablePairs.removeFirst()
            inUsePairs[pairTuple.key] = pairTuple.value
            return (pairTuple.value, false)
        } else if inventory().totalCount >= settings.maxPairs {
            return nil
        } else {
            let newPair = try makePair()
            inUsePairs[newPair.pairId.text] = newPair
            return (newPair, true)
        }
    }

    func pair(for id: String) -> Pair? {
        return inUsePairs[id] ?? availablePairs.first(where: { $0.key == id })?.value
    }

    func inventory() -> PairPoolInventory {
        PairPoolInventory(availableCount: availablePairs.count,
                          inUseCount: inUsePairs.count,
                          totalCount: availablePairs.count + inUsePairs.count)
    }

    func shouldTriggerRefill() -> Bool {
        refillPairCount() > 0
    }

    func refillPairCount() -> Int {
        let currentInventory = inventory()
        guard currentInventory.availableCount < settings.minPairs,
              currentInventory.totalCount < settings.maxPairs else {
            return 0
        }

        let pairsNeededToReachMin = max(settings.minPairs - currentInventory.availableCount, 0)
        let headroom = max(settings.maxPairs - currentInventory.totalCount, 0)
        return min(pairsNeededToReachMin, headroom)
    }

    /// Returns a pair from use to the pool.
    ///
    /// With `discardIfPoolIsAtCapacity`, a pair is discarded instead when the pool holds more
    /// than `maxPairs` -- which a background refill racing an on-demand pairing can cause.
    /// More than, not as many as: the count includes the pair being returned, so "at least"
    /// discarded a pair on every release once the pool had grown to `maxPairs`, shrinking it
    /// the moment it reached its cap. The caller owes the relay a drop for a discarded pair.
    mutating func moveToAvailable(pairId: String,
                                  discardIfPoolIsAtCapacity: Bool = false) -> PairReturnDisposition {
        let isOverCapacity = inventory().totalCount > settings.maxPairs
        if let pair = inUsePairs.removeValue(forKey: pairId) {
            availablePairs.removeAll { $0.key == pairId }

            if discardIfPoolIsAtCapacity && isOverCapacity {
                logger.info("Discarding Pair \(pairId) because the pool holds more than the maxPairs setting of \(settings.maxPairs).")
                return .discardedExcessCapacity
            }

            availablePairs.append((key: pairId, value: pair))
            logger.info("Placing Pair \(pairId) in availablePairs. Count: \(inventory().totalCount) total, \(inventory().availableCount) available.")
            return .returnedToAvailable
        }

        return .pairNotFound
    }

    /// Removes a pair, reporting whether it was here to remove.
    ///
    /// The answer decides whether the caller owes the relay a drop: naming a pair the relay
    /// never held, or already deleted, is noise in its log for no gain.
    @discardableResult
    mutating func removePair(pairId: String) -> Bool {
        let removedInUse = inUsePairs.removeValue(forKey: pairId) != nil
        let originalCount = availablePairs.count
        availablePairs.removeAll { $0.key == pairId }

        let removed = removedInUse || availablePairs.count != originalCount
        if removed {
            logger.info("Removing Pair \(pairId) from PairPool")
        }
        return removed
    }

    /// Removes every available pair and reports which, so they can be dropped on the relay.
    mutating func removeAvailablePairs() -> [String] {
        let removed = availablePairs.map(\.key)
        if !removed.isEmpty {
            logger.info("Removing \(removed.count) available pairs from PairPool")
        }
        availablePairs.removeAll()
        return removed
    }

    /// Removes everything, in use included, and reports which.
    mutating func removeAllPairs() -> [String] {
        let removed = Array(allPairs().keys)
        inUsePairs.removeAll()
        availablePairs.removeAll()
        if !removed.isEmpty {
            logger.info("Removing all \(removed.count) pairs from PairPool")
        }
        return removed
    }

    mutating func moveToAvailable(_ pair: Pair) -> PairReturnDisposition {
        inUsePairs.removeValue(forKey: pair.pairId.text)
        availablePairs.removeAll { $0.key == pair.pairId.text }

        availablePairs.append((key: pair.pairId.text, value: pair))
        logger.info("Placing Pair \(pair.pairId.hex) in availablePairs")
        return .returnedToAvailable
    }

    func allPairs() -> [String: Pair] {
        var dict = Dictionary(uniqueKeysWithValues: availablePairs)
        for (key, value) in inUsePairs {
            dict[key] = value
        }
        return dict
    }

    mutating func insertIntoInUse(_ pair: Pair) {
        inUsePairs[pair.pairId.text] = pair
    }
}
