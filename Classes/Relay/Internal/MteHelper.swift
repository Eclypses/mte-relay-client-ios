// The MIT License (MIT)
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
import os


class MteHelper {
    
    private let logger = PackageLogger.makeLogger(for: MteHelper.self)
    private let settings: RelayHostSettings
    
    private var pairPool: PairPool
    private let pairPoolLock = NSLock()
    private let cryptoOperationLock = NSLock()
    
    weak var delegate: MteHelperDelegate?

    init(settings: RelayHostSettings = RelayHostSettings()) {
        self.settings = settings
        self.pairPool = PairPool(settings: settings)
    }
    
    /// The pairing inputs new pairs are built with, and the host they are minted against.
    ///
    /// Both windows come from discovery and neither has a default past the point it has
    /// answered: each end constructs its decoder from them, so a disagreement is no pair
    /// at all rather than a degraded one, and nothing in the failure says why.
    private var sequenceWindow = Discovery.sequenceWindowDefault
    private var timeWindow = UInt64(Discovery.timeWindowDefault)
    private var pairingHost: String?

    func updatePairingInputs(sequenceWindow: Int, timeWindow: UInt64, host: String?) {
        withPairPoolLock {
            self.sequenceWindow = sequenceWindow
            self.timeWindow = timeWindow
            self.pairingHost = host
            pairPool.configure(sequenceWindow: sequenceWindow, timeWindow: timeWindow, host: host)
        }
    }

    func currentSequenceWindow() -> Int {
        withPairPoolLock { sequenceWindow }
    }

    func currentTimeWindow() -> UInt64 {
        withPairPoolLock { timeWindow }
    }

    func createPairDictionary(count: Int) throws -> [String: Pair] {
        logger.info("Creating new pair dictionary")
        return try withPairPoolLock {
            pairPool.configure(sequenceWindow: sequenceWindow, timeWindow: timeWindow, host: pairingHost)
            try pairPool.createNew(count: count)
            return pairPool.allPairs()
        }
    }
    
    func registerNewPairedPair(_ pair: Pair) {
        withPairPoolLock {
            pairPool.insertIntoInUse(pair)
        }
    }
    
    // MARK: Encode Functions
    
    func encode(pairId: String?, plaintext: String) async throws -> EncodeResult {
        let (pair, encodeResult) = try await resolveEncodePair(pairId: pairId)
        encodeResult.encodedStr = try encoding(with: pair) {
            try pair.encode(plaintext: plaintext)
        }
        return encodeResult
    }
    
    func encode(pairId: String?, bytes: [UInt8]) async throws -> EncodeResult {
        let (pair, encodeResult) = try await resolveEncodePair(pairId: pairId)
        encodeResult.encodedBytes = try encoding(with: pair) {
            try pair.encode(bytes: bytes)
        }
        return encodeResult
    }
    
    // MARK: Encode Stream Chunking Functions
    
    func startEncrypt(pairId: String?) async throws -> EncodeResult {
        let (pair, encodeResult) = try await resolveEncodePair(pairId: pairId)
        try encoding(with: pair) {
            try pair.startEncrypt()
        }
        return encodeResult
    }
    
    func encryptChunk(pairId: String, buffer: inout [UInt8]) async throws -> EncodeResult {
        let (pair, encodeResult) = try await resolveEncodePair(pairId: pairId)
        try encoding(with: pair) {
            try pair.encryptChunk(buffer: &buffer)
        }
        return encodeResult
    }
    
    func finishEncrypt(pairId: String) async throws -> EncodeResult {
        let (pair, encodeResult) = try await resolveEncodePair(pairId: pairId)
        encodeResult.encodedBytes = try encoding(with: pair) {
            try pair.finishEncrypt()
        }
        return encodeResult
    }
    
    
    /// Runs one encoder operation, discarding the pair if the codec refuses it.
    ///
    /// An encoder that fails will fail the same way next time. State is saved only on
    /// success, so the pair keeps the state it had, and the next request that selects it
    /// repeats the failure -- a poisoned pair that stays in the pool being handed out.
    ///
    /// The pair-replacement machinery keys on relay status codes, which only arrive when a
    /// request reaches the relay. A local codec failure happens before a byte is sent, so
    /// nothing else in the client is watching for it.
    ///
    /// `mte_status_drbg_seedlife_reached` is the case that prompted this, and it is the least
    /// likely one: the interval is 2^48 operations per codec and a pair may not outlive
    /// `maxPairSeconds`, so reaching it would take about 2.9 billion operations a second on
    /// one pair. The failures worth catching are the ordinary ones -- a saved state that did
    /// not restore, a state corrupted in storage -- which this covers by not asking why.
    ///
    /// Encode only. A decode failure can mean the payload was wrong rather than the pair, and
    /// the relay-driven recovery already decides what a refusal implies for the pair.
    ///
    /// Discarding also owes the relay a drop, which `discardPair` records.
    private func encoding<T>(with pair: Pair, _ body: () throws -> T) throws -> T {
        do {
            return try withCryptoOperationLock(body)
        } catch {
            // The crypto lock is released by the time this runs, so taking the pool lock here
            // cannot deadlock against another operation on the same pair.
            logger.error("Discarding pair \(pair.pairId.hex): the encoder refused an operation: \(error.localizedDescription)")
            discardPair(pairId: pair.pairId.text)
            throw error
        }
    }

    // MARK: Decode Functions
    
    func decode(pairId: String, encoded: String) throws -> DecodeResult {
        let (pair, decodeResult) = try resolveDecodePair(pairId: pairId)
        decodeResult.decodedStr = try withCryptoOperationLock {
            try pair.decode(encoded: encoded)
        }
        return decodeResult
    }
    
    func decode(pairId: String, encoded: [UInt8]) throws -> DecodeResult {
        let (pair, decodeResult) = try resolveDecodePair(pairId: pairId)
        decodeResult.decodedBytes = try withCryptoOperationLock {
            try pair.decode(encoded: encoded)
        }
        return decodeResult
    }
    
    
    // MARK: Decode Stream Chunking Functions
    
    func startDecrypt(pairId: String) throws -> DecodeResult {
        let (pair, decodeResult) = try resolveDecodePair(pairId: pairId)
        try withCryptoOperationLock {
            try pair.startDecrypt()
        }
        return decodeResult
    }
    
    func decryptChunk(pairId: String, bytes: [UInt8]) throws -> DecodeResult {
        let (pair, decodeResult) = try resolveDecodePair(pairId: pairId)
        decodeResult.decodedBytes = try withCryptoOperationLock {
            try pair.decryptChunk(buffer: bytes)
        }
        return decodeResult
    }
    
    func finishDecrypt(pairId: String) throws -> DecodeResult {
        let (pair, decodeResult) = try resolveDecodePair(pairId: pairId)
        decodeResult.decodedBytes = try withCryptoOperationLock {
            try pair.finishDecrypt()
        }
        return decodeResult
    }
    
    // MARK: Public Cleanup Function
    
    func releasePair(pairId: String,
                     discardIfPoolIsAtCapacity: Bool = false) {
        withPairPoolLock {
            let disposition = pairPool.moveToAvailable(pairId: pairId,
                                                       discardIfPoolIsAtCapacity: discardIfPoolIsAtCapacity)
            // A pair dropped here still exists on the relay, which keeps refreshing it and
            // counts it against maxPairsPerClient until it is named in a drop list.
            if disposition == .discardedExcessCapacity {
                pendingDrops.append(pairId)
            }
        }
    }

    func discardPair(pairId: String) {
        withPairPoolLock {
            if pairPool.removePair(pairId: pairId) {
                pendingDrops.append(pairId)
            }
        }
    }

    @discardableResult
    func discardAvailablePairs() -> Int {
        withPairPoolLock {
            let removed = pairPool.removeAvailablePairs()
            pendingDrops.append(contentsOf: removed)
            return removed.count
        }
    }

    /// Discards every pair, in use included, and owes the relay a drop for each.
    ///
    /// For the paths that abandon a whole pool: a full repair, or a relay that issues a new
    /// client id. Those must drop *before* the old client id is cleared -- once it is gone the
    /// client cannot name its own pairs, and they sit on the relay until they age out.
    @discardableResult
    func discardAllPairs() -> Int {
        withPairPoolLock {
            let removed = pairPool.removeAllPairs()
            pendingDrops.append(contentsOf: removed)
            return removed.count
        }
    }

    func addRepairedPairToAvailable(_ pair: Pair) {
        withPairPoolLock {
            _ = pairPool.moveToAvailable(pair)
        }
    }

    // MARK: The drop list

    /// Pairs this client has finished with, which the next keep-alive asks the relay to delete.
    ///
    /// Section 11 made the client authoritative: one keep-alive refreshes *every* pair the
    /// relay holds for this client and deletes exactly the ones named in `drop`. The relay no
    /// longer prunes a live client's pairs behind its back -- which is the guarantee this
    /// design exists for, and the reason the client now owes it an accounting. A client that
    /// never names a discarded pair grows its footprint until `maxPairsPerClient`, and then
    /// pairing fails outright with 490 `pair_limit`.
    ///
    /// Guarded by the pair pool lock, because every entry comes from a pool mutation.
    private var pendingDrops: [String] = []

    /// Takes on ids this process never held, so they can be handed back.
    ///
    /// For pairs a previous launch left on the relay: there is no pool entry to remove and no
    /// MTE state to discard, only a debt to settle.
    func oweDrops(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        withPairPoolLock {
            let known = Set(pendingDrops)
            pendingDrops.append(contentsOf: ids.filter { !known.contains($0) })
        }
    }

    /// The ids to offer the relay on the next keep-alive, capped at what it will accept.
    func pendingDropIds(limit: Int) -> [String] {
        withPairPoolLock {
            Array(pendingDrops.prefix(max(0, limit)))
        }
    }

    /// Forgets the ids the relay confirmed it deleted.
    ///
    /// Only the acknowledged ones, never the whole list: a discard that happened while the
    /// keep-alive was in flight is still owed, and clearing wholesale would lose it silently.
    func acknowledgeDrops(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        withPairPoolLock {
            let acknowledged = Set(ids)
            pendingDrops.removeAll { acknowledged.contains($0) }
        }
    }

    /// Every pair this host currently holds, in use or available.
    ///
    /// Keep-alive touches all of them: a pair sitting idle in the pool is exactly the one at
    /// risk of expiring on the server, and an in-use pair may be mid-way through a long stream.
    func allPairIds() -> [String] {
        withPairPoolLock {
            Array(pairPool.allPairs().keys)
        }
    }

    /// Bytes the MKE trailer adds to a streamed upload.
    ///
    /// Read-only: it looks the pair up rather than leasing one, because this answers a
    /// question about size before any of the file is read, and taking a pair out of the pool
    /// to ask it would be a side effect the caller did not request.
    func encryptFinishBytes(pairId: String) throws -> Int {
        let pair: Pair? = withPairPoolLock { pairPool.allPairs()[pairId] }
        guard let pair else {
            throw RelayClientError.requestPreparationFailed
        }
        return withCryptoOperationLock { pair.getFinishEncryptBytes() }
    }

    func pairPoolInventory() -> PairPoolInventory {
        withPairPoolLock {
            pairPool.inventory()
        }
    }

    func shouldTriggerPairRefill() -> Bool {
        withPairPoolLock {
            pairPool.shouldTriggerRefill()
        }
    }

    func pairRefillRequestCount() -> Int {
        withPairPoolLock {
            pairPool.refillPairCount()
        }
    }
    
    // MARK: private Functions
    
    private func getNextPair() async throws -> Pair {
        if let resolvedPair = try acquireAvailableOrNewPair() {
            return try await finalizeAcquiredPair(resolvedPair)
        }

        let waitInterval = settings.acquisitionWaitTime
        if waitInterval > 0 {
            try await Task.sleep(nanoseconds: UInt64(waitInterval * 1_000_000_000))
            if let resolvedPair = try acquireAvailableOrNewPair() {
                return try await finalizeAcquiredPair(resolvedPair)
            }
        }

        throw RelayClientError.pairCapacityExhausted(settings.maxPairs)
    }

    private func acquireAvailableOrNewPair() throws -> (Pair, Bool)? {
        try withPairPoolLock {
            try pairPool.getNextAvailablePair()
        }
    }

    private func finalizeAcquiredPair(_ resolvedPair: (Pair, Bool)) async throws -> Pair {
        let (pair, isNew) = resolvedPair
        if isNew {
            logger.info("Requesting pairing for new pair \(String(describing: pair.pairId))")
            do {
                guard let delegate else { throw RelayClientError.pairingFailed("the host that owns this pool is gone") }
                try await delegate.pairingNeeded(for: pair)
            } catch {
                // The pool counted this pair from the moment it was minted, so a pairing that
                // failed -- offline, relay down -- left a pair that was never paired holding a
                // place up to maxPairs. Enough of them and the pool reported itself exhausted
                // without a single usable pair in it. No drop is owed: the relay has none.
                withPairPoolLock { _ = pairPool.removePair(pairId: pair.pairId.text) }
                throw error
            }
        }
        if shouldTriggerPairRefill() {
            delegate?.pairRefillNeeded()
        }
        return pair
    }
    
    private func resolveEncodePair(pairId: String?) async throws -> (Pair, EncodeResult) {
        let encodeResult = EncodeResult()
        var pair: Pair!
        if let id = pairId {
            guard let resolved = withPairPoolLock({ pairPool.pair(for: id) }) else {
                let errorMessage = "Pair \(id) not found. Unable to continue."
                logger.error("\(errorMessage)")
                throw errorMessage.relayError
            }
            pair = resolved
        } else {
            pair = try await getNextPair()
        }
        encodeResult.pairId = pair.pairId.text
        return (pair, encodeResult)
    }
    
    private func resolveDecodePair(pairId: String) throws -> (Pair, DecodeResult) {
        let decodeResult = DecodeResult()
        guard let pair = withPairPoolLock({ pairPool.pair(for: pairId) }) else {
            let errorMessage = "Pair \(pairId) not found. Unable to continue."
            logger.error("\(errorMessage)")
            throw errorMessage.relayError
        }
        decodeResult.pairId = pair.pairId.text
        return (pair, decodeResult)
    }
    
    // MARK: Utility Functions
    
    
    func getFinishEncryptBytes(pairId: String) -> Int {
        let pair = withPairPoolLock { pairPool.pair(for: pairId) }
        return pair?.getFinishEncryptBytes() ?? 0
    }
    
    // MARK: Cleanup Function
    func cleanup() {
        delegate = nil
        withPairPoolLock {
            pairPool = PairPool()
            // Nothing can be sent from here -- this runs on deinit, where there is no await --
            // so the list goes with the pool rather than pretending it will be flushed.
            pendingDrops.removeAll()
        }
    }

    private func withPairPoolLock<T>(_ action: () throws -> T) rethrows -> T {
        pairPoolLock.lock()
        defer { pairPoolLock.unlock() }
        return try action()
    }

    private func withCryptoOperationLock<T>(_ action: () throws -> T) rethrows -> T {
        cryptoOperationLock.lock()
        defer { cryptoOperationLock.unlock() }
        return try action()
    }

    private func shortPairId(_ pairId: String) -> String {
        String(pairId.prefix(8))
    }

}

