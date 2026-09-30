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

import Mte
import RelayWire

class Pair : MteEntropyCallback, MteNonceCallback {
    
    /// 16 bytes with three spellings. The REQUEST frame carries the raw bytes, the
    /// control plane carries `text`, and the relay's logs print `hex`; the previous
    /// generation used one opaque 32-character string for all three.
    let pairId: PairId
    var encPersStr: String!
    var decPersStr: String!
    var encKyber: MteKyber!
    var decKyber: MteKyber!
    var encMyPublicKey: [UInt8]!
    var encPeerEncryptedSecret: [UInt8]!
    var decMyPublicKey: [UInt8]!
    var decPeerEncryptedSecret: [UInt8]!
    var encNonce: UInt64!
    var decNonce: UInt64!
    var encoder: MteMkeEnc!
    var decoder: MteMkeDec!
    var encoderState: [UInt8]!
    var decoderState: [UInt8]!
    var pairType: Int!
    private let logger = PackageLogger.makeLogger(for: Pair.self)
    private let stateLock = NSLock()
    
    /// The two windows this pair's decoder is built with, both from discovery.
    ///
    /// Section 11: "A client MUST take both from discovery and MUST NOT carry a default of
    /// its own past the point where discovery has answered." They are held because the
    /// decoder is rebuilt after the key exchange rather than in this initialiser.
    ///
    /// The time window used to be hardcoded to 0 here, on the reasoning that the relay
    /// said nothing about it. It does now, and it ships 1000 -- while Android hardcoded 10
    /// and the browser 1000. Three implementations, three values, and a disagreement is
    /// not a degraded pair but no pair at all: every decode fails from the first frame and
    /// nothing in the error says why.
    private let sequenceWindow: Int
    private let timeWindow: UInt64

    // MARK: Initializer for no stored states

    /// - Parameters:
    ///   - transport: which personalization prefix to mint under. The relay rejects a
    ///     prefix that does not match the transport the string arrived on, and it checks
    ///     both strings of a pair, because its encoder takes this client's decoder string.
    ///   - host: the relay origin host as this client sees it. Part of the grammar, and
    ///     what keeps two relays from ever minting the same string.
    init(sequenceWindow: Int,
         timeWindow: UInt64,
         transport: Personalization.Transport = .http,
         host: String? = nil) throws {
        try MteLicense.require()
        self.sequenceWindow = sequenceWindow
        self.timeWindow = timeWindow
        pairId = PairId.random()
        encPersStr = try Personalization.mint(transport: transport, host: host)
        decPersStr = try Personalization.mint(transport: transport, host: host)
        
        encKyber = try MteKyber(strength: KyberStrength.K1024)
        let enckeyResult = encKyber.createKeyPair()
        try checkKyberStatus(status: enckeyResult.status)
        encMyPublicKey = enckeyResult.publicKey
        
        decKyber = try MteKyber(strength: KyberStrength.K1024)
        let deckeyResult = decKyber.createKeyPair()
        try checkKyberStatus(status: deckeyResult.status)
        decMyPublicKey = deckeyResult.publicKey
        
    }
    
    // MARK: Initializer for stored states
    init(pairId: PairId,
         encoderState: [UInt8],
         decoderState: [UInt8],
         sequenceWindow: Int,
         timeWindow: UInt64) throws {
        try MteLicense.require()
        self.sequenceWindow = sequenceWindow
        self.timeWindow = timeWindow
        self.pairId = pairId
        self.encoder = try MteMkeEnc()
        self.encoderState = encoderState
        self.decoder = try MteMkeDec()
        self.decoderState = decoderState
    }
    
    func createEncoderAndDecoder() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        try instantiateEncoder()
        try instantiateDecoder()
    }
    
    func instantiateEncoder() throws {
        encoder = try MteMkeEnc()
        pairType = 0
        encoder.setEntropyCallback(self)
        encoder.setNonceCallback(self)
        let status = encoder.instantiate(encPersStr)
        try checkMteStatus(function: #function, status: status)
        // Uncomment to confirm encoder state value and compare with Server decoder state. This is a particularly useful debugging tool.
        // debugPrint("Pair \(pairId) EncoderState: \(encoder.saveStateB64()!)")
        encoderState = encoder.saveState()
    }
    
    func instantiateDecoder() throws {
        // Both windows come from discovery. Neither has a local default past this point.
        decoder = try MteMkeDec(timeWindow, sequenceWindow)
        pairType = 1
        decoder.setEntropyCallback(self)
        decoder.setNonceCallback(self)
        let status = decoder.instantiate(decPersStr)
        try checkMteStatus(function: #function, status: status)
        // Uncomment to confirm decoder state value and compare with Server encoder state. This is a particularly useful debugging tool.
        // debugPrint("Pair \(pairId) DecoderState: \(decoder.saveStateB64()!)")
        decoderState = decoder.saveState()
    }
    
    // MARK: Encode
    
    func encode(plaintext: String) throws -> String {
        stateLock.lock()
        defer { stateLock.unlock() }
        try restoreEncoderState()
        let encodeResult = encoder.encodeB64(plaintext)
        try checkMteStatus(function: #function, status: encodeResult.status)
        encoderState = encoder.saveState()
        return encodeResult.encoded
    }
    
    func encode(bytes: [UInt8]) throws -> [UInt8] {
        stateLock.lock()
        defer { stateLock.unlock() }
        try restoreEncoderState()
        let encodeResult = encoder.encode(bytes)
        try checkMteStatus(function: #function, status: encodeResult.status)
        encoderState = encoder.saveState()
        return Array(encodeResult.encoded)
    }
    
    // MARK: Encoder Stream Chunking
    
    func startEncrypt() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        try restoreEncoderState()
        let status = encoder.startEncrypt()
        try checkMteStatus(function: #function, status: status)
        // Do not save state until chunking operation is complete!
    }
    
    func encryptChunk(buffer: inout [UInt8]) throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        let status = encoder.encryptChunk(&buffer)
        try checkMteStatus(function: #function, status: status)
    }
    
    func finishEncrypt() throws -> [UInt8] {
        stateLock.lock()
        defer { stateLock.unlock() }
        let finishEncryptResult = encoder.finishEncrypt()
        try checkMteStatus(function: #function, status: finishEncryptResult.status)
        encoderState = encoder.saveState()
        return Array(finishEncryptResult.encoded)
    }
    
    
    // MARK: Decode
    
    func decode(encoded: String) throws -> String {
        stateLock.lock()
        defer { stateLock.unlock() }
        try restoreDecoderState()
        let decodeResult = decoder.decodeStrB64(encoded)
        try checkMteStatus(function: #function, status: decodeResult.status)
        decoderState = decoder.saveState()
        return decodeResult.str
    }
    
    func decode(encoded: [UInt8]) throws -> [UInt8] {
        stateLock.lock()
        defer { stateLock.unlock() }
        try restoreDecoderState()
        let decodeResult = decoder.decode(encoded)
        try checkMteStatus(function: #function, status: decodeResult.status)
        decoderState = decoder.saveState()
        return Array(decodeResult.decoded)
    }
    
    // MARK: Decoder Stream Chunking
    
    func startDecrypt() throws {
        stateLock.lock()
        defer { stateLock.unlock() }
        try restoreDecoderState()
        let status = decoder.startDecrypt()
        try checkMteStatus(function: #function, status: status)
        // Do not save state until chunking operation is complete!
    }
    
    func decryptChunk(buffer: [UInt8]) throws -> [UInt8] {
        stateLock.lock()
        defer { stateLock.unlock() }
        let decodeResult: (data: ArraySlice<UInt8>, status: mte_status) = decoder.decryptChunk(buffer)
        try checkMteStatus(function: #function, status: decodeResult.status)
        return Array(decodeResult.data)
    }
    
    func finishDecrypt() throws -> [UInt8] {
        stateLock.lock()
        defer { stateLock.unlock() }
        let decryptFinishResult: (data: ArraySlice<UInt8>, status: mte_status) = decoder.finishDecrypt()
        try checkMteStatus(function: #function, status: decryptFinishResult.status)
        decoderState = decoder.saveState()
        return Array(decryptFinishResult.data)
    }
    
    // MARK: State Functions
    
    /// Restores the encoder, or says why it cannot.
    ///
    /// `encoder` and `encoderState` are only populated once the relay has answered the
    /// pairing exchange, so both are nil on a pair that was built but never paired. Reaching
    /// here with either missing used to trap: a `fatalError` is a process abort, which in an
    /// app is a crash and in a test suite kills the host and silently truncates the run.
    func restoreEncoderState() throws {
        guard let encoder, let encoderState else {
            throw "Encoder state is unavailable; this pair was never paired with a relay."
                .relayError
        }
        try checkMteStatus(function: #function, status: encoder.restoreState(encoderState))
    }

    func restoreDecoderState() throws {
        guard let decoder, let decoderState else {
            throw "Decoder state is unavailable; this pair was never paired with a relay."
                .relayError
        }
        try checkMteStatus(function: #function, status: decoder.restoreState(decoderState))
    }
    
    func getEncoderState(state: inout [UInt8]) {
        stateLock.lock()
        defer { stateLock.unlock() }
        state = encoderState
    }
    
    func getDecoderState(state: inout [UInt8]) {
        stateLock.lock()
        defer { stateLock.unlock() }
        state = decoderState
    }

    func traceStateSnapshot() -> (encoder: String, decoder: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (stateFingerprint(encoderState), stateFingerprint(decoderState))
    }
    
    func checkMteStatus(function: String, status: mte_status) throws {
        if status != mte_status_success {
            let errorMessage = "Status: \(MteBase.getStatusName(status)). Description: \(MteBase.getStatusDescription(status))"
            logger.error("\(errorMessage)")
            throw errorMessage.relayError
        }
    }
    
    func getFinishEncryptBytes() -> Int {
        return encoder.encryptFinishBytes()
    }
    
    // MARK: Status Functions
    
    func checkKyberStatus(status: Int32) throws {
        if KyberResultCode(status).intValue != KyberResultCode.success.intValue {
            throw KyberResultCode(status).stringValue.relayError
        }
    }
    
    func entropyCallback(_ minEntropy: Int,
                         _ minLength: Int,
                         _ maxLength: UInt64,
                         _ entropyInput: inout [UInt8],
                         _ eiBytes: inout UInt64,
                         _ entropyLong: inout UnsafeMutableRawPointer?) -> mte_status {
        if minLength == 0 && maxLength == 0 {
            entropyInput = []
            logger.info("--------------------------------------\nMTE Trial Build Detected! It offers no Security guarantees. Do not run this in Production!\n--------------------------------------")
        } else {
            // Checked before use, not force-unwrapped. These are nil until the relay answers
            // the pairing exchange, and the unwrap happened inside the `inout` argument --
            // before the do/catch below, so the catch never saw it and the process aborted
            // instead. Returning the status this function already reports is what the caller
            // is prepared for.
            guard pairType != nil,
                  pairType == 1 ? (decKyber != nil && decPeerEncryptedSecret != nil)
                                : (encKyber != nil && encPeerEncryptedSecret != nil) else {
                logger.error("Entropy requested for a pair that has no key material; it was never paired.")
                return mte_status_drbg_catastrophic
            }
            do {
                switch pairType {
                case 1:
                    var decDecryptSecretResult = decKyber.decryptSecret(encryptedSecret: &decPeerEncryptedSecret)
                    try checkKyberStatus(status: decDecryptSecretResult.status)
                    if decDecryptSecretResult.secret.count < minLength || decDecryptSecretResult.secret.count > maxLength {
                        throw "mte_status_drbg_catastrophic".relayError
                    }
                    entropyInput = decDecryptSecretResult.secret
                    decDecryptSecretResult.secret.resetBytes(in: 0..<decDecryptSecretResult.secret.count)
                default:
                    var encDecryptSecretResult = encKyber.decryptSecret(encryptedSecret: &encPeerEncryptedSecret)
                    try checkKyberStatus(status: encDecryptSecretResult.status)
                    if encDecryptSecretResult.secret.count < minLength || encDecryptSecretResult.secret.count > maxLength {
                        throw "mte_status_drbg_catastrophic".relayError
                    }
                    entropyInput = encDecryptSecretResult.secret
                    encDecryptSecretResult.secret.resetBytes(in: 0..<encDecryptSecretResult.secret.count)
                }
            } catch {
                return mte_status_drbg_catastrophic
            }
        }
        return mte_status_success 
    }
    
    func nonceCallback(_ minLength: Int, _ maxLength: Int, _ nonce: inout [UInt8], _ nBytes: inout Int) {
        var nCopied: Int = 0
        switch pairType {
        case 1:
            nCopied = min(nonce.count, MemoryLayout.size(ofValue: decNonce))
            for i in 0..<nCopied {
                nonce[i] = UInt8(UInt64(decNonce >> (i * 8)) & 0xFF)
            }
            decNonce = 0
        default:
            nCopied = min(nonce.count, MemoryLayout.size(ofValue: encNonce))
            for i in 0..<nCopied {
                nonce[i] = UInt8(UInt64(encNonce >> (i * 8)) & 0xFF)
            }
            encNonce = 0
        }
        if nCopied < minLength {
            for i in nCopied..<minLength {
                nonce[i] = 0
            }
            nBytes = minLength
        }
        else {
            nBytes = nCopied
        }
    }

    /// Hex, because that is the spelling the relay's own logs print: a short id here has
    /// to be greppable against the server side.
    private func shortPairId() -> String {
        String(pairId.hex.prefix(8))
    }

    private func stateFingerprint(_ state: [UInt8]?) -> String {
        guard let state, !state.isEmpty else { return "empty" }
        let b64 = Data(state).base64EncodedString()
        return String(b64.suffix(24))
    }
}
