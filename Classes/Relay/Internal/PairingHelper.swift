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
import os

class PairingHelper {
    
    private static let logger = PackageLogger.makeLogger(for: PairingHelper.self)

    /// Reads `{"clientId":"<token>","relay":{...discovery...}}`.
    ///
    /// Parsed with `RelayWire`'s reader rather than `JSONDecoder`, so the auth response
    /// gets the same strictness as everything else on the wire: duplicate keys refused,
    /// number text preserved, no silent coercion.
    ///
    /// Both members are required in frame v2. The relay object is not optional any more:
    /// the sequence and time windows are pairing inputs, so there is no "relay without
    /// discovery" case left to degrade into.
    private static func readAuthResponse(_ data: Data) throws -> RelayAuthResult {
        let obj = try Json.parseObject(String(decoding: data, as: UTF8.self))

        guard let clientId = obj["clientId"]?.stringValue else {
            throw "The relay auth response carried no clientId.".relayError
        }
        let token = try Token.parse(clientId)

        guard let relay = obj["relay"]?.objectValue else {
            throw """
                The relay returned no discovery object. Frame version 2 requires one: the \
                sequence and time windows are pairing inputs and there is nothing safe to \
                assume in their absence.
                """.relayError
        }
        let discovery = try Discovery.parse(relay)

        guard discovery.selectFrameVersion() != nil else {
            throw """
                The relay speaks frame versions \(discovery.frameVersions) and this client \
                speaks [\(Metadata.frameVersion)]. Upgrade the relay.
                """.relayError
        }
        return RelayAuthResult(token: token, discovery: discovery)
    }

    private struct PairingRequestEnvelope: Codable {
        let clientId: String
        let pairs: [PairingRequest]
    }
    
    /// `X-MTE-Relay-Route: <client id hex>`, the same value for the client's life.
    ///
    /// The previous generation carried an opaque value the relay minted at auth and the
    /// client echoed. Section 11 makes it the client id hex, derived from the token, so
    /// there is nothing to mint, nothing to echo and nothing to lose track of -- and a
    /// consistent hash in front of a multi-replica relay keeps one client on the replica
    /// holding its pair state.
    static func routeHeaders(_ token: Token?) -> [String: String] {
        guard let token else { return [:] }
        return [Discovery.routeHeader: token.clientIdHex]
    }

    /// Authenticate, adopt discovery, then pair -- in that order, which is now the whole
    /// point of this function existing.
    ///
    /// `adoptDiscovery` runs between the two calls rather than after both. The previous
    /// order built the pairs first and adopted the relay's settings afterwards, which was
    /// survivable only because the one setting in play happened to match on both sides.
    /// Frame v2 makes both windows pairing inputs: a pair built before they are adopted
    /// is constructed with different numbers from the relay's decoder, and every decode
    /// fails from its first frame with nothing in the error to say why.
    static func initialPairingWithHost(hostUrl: String,
                                       pairCount: Int,
                                       currentClientId: String,
                                       mteHelper: MteHelper,
                                       httpClient: RelayHTTPClient,
                                       adoptDiscovery: (Discovery) async throws -> Void) async throws -> RelayAuthResult {
        let auth = try await verifyRelayServer(hostUrl: hostUrl,
                                               currentClientId: currentClientId,
                                               httpClient: httpClient)

        // Before any pair exists.
        try await adoptDiscovery(auth.discovery)

        let pairDictionary = try mteHelper.createPairDictionary(count: pairCount)
        try await pair(hostUrl: hostUrl,
                       clientId: auth.token.text,
                       pairDictionary: pairDictionary,
                       mteHelper: mteHelper,
                       httpClient: httpClient,
                       token: auth.token)
        return auth
    }
    
    static func addPair(hostUrl: String,
                        token: Token,
                        pair: Pair,
                        mteHelper: MteHelper,
                        httpClient: RelayHTTPClient) async throws {
        try await PairingHelper.pair(hostUrl: hostUrl,
                                     clientId: token.text,
                                     pairDictionary: [pair.pairId.text: pair],
                                     mteHelper: mteHelper,
                                     httpClient: httpClient,
                                     token: token)
    }

    static func addPairs(hostUrl: String,
                         token: Token,
                         pairs: [Pair],
                         mteHelper: MteHelper,
                         httpClient: RelayHTTPClient) async throws {
        let pairDictionary = Dictionary(uniqueKeysWithValues: pairs.map { ($0.pairId.text, $0) })
        try await PairingHelper.pair(hostUrl: hostUrl,
                                     clientId: token.text,
                                     pairDictionary: pairDictionary,
                                     mteHelper: mteHelper,
                                     httpClient: httpClient,
                                     token: token)
    }
    
    /// Tells the relay these pairs are still in use, so it does not expire them.
    ///
    /// The relay drops a client's pair state after an idle timeout. Without this a client that
    /// goes quiet — a backgrounded app, a user reading a screen — comes back to pairs the
    /// server has forgotten and pays for a full re-pair on its next request, or gets a repair
    /// status it has to recover from. The interval is a third of the server's timeout, so a
    /// pair is touched twice before it can expire.
    ///
    /// Failure is logged and swallowed: a missed keep-alive is not a reason to fail anything
    /// the caller asked for, and the next request will repair the session if it has to.
    /// One call refreshes every pair this client holds; `drop` names only the ones to
    /// delete.
    ///
    /// That is the whole change from the previous generation, which listed every pair id
    /// to keep and cost the relay two store calls per pair. A client that still sends
    /// `pairIds` gets 200 and no effect, silently -- which is why the body is built by
    /// `Keepalive` in `RelayWire` rather than by a struct here.
    /// Refreshes every pair this client holds and deletes the ones in `drop`.
    ///
    /// `.success` when the relay accepted it. The caller forgets a dropped pair only then: a
    /// keep-alive answered 503 keeps every pair on the client side, and a drop list discarded on
    /// a failed call would leave those pairs on the relay with nothing left to name them. A
    /// client certificate or trust failure comes back as that error, so the caller can stop; any
    /// other is a `RelayStringError` carrying the status when the relay answered.
    @discardableResult
    static func keepAlive(hostUrl: String,
                          token: Token,
                          drop: [String] = [],
                          httpClient: RelayHTTPClient) async -> Result<Void, Error> {
        do {
            let body = Keepalive.body(token: token, drop: drop)
            let connectionModel = InternalConnectionModel(url: hostUrl,
                                                          method: RelayMethod.POST,
                                                          route: Discovery.keepaliveEndpoint,
                                                          payload: Data(body.utf8),
                                                          contentType: "application/json; charset=utf-8",
                                                          // Client-scoped: it must reach the
                                                          // replica holding this client's pairs.
                                                          requestHeaders: routeHeaders(token))
            let callResult = await PairingHelper.call(connectionModel: connectionModel,
                                                      httpClient: httpClient)
            switch callResult {
            case .success:
                logger.info("Keep-alive sent to \(hostUrl), dropping \(drop.count) pairs")
                return .success(())
            case .passThrough(let error):
                logger.error("Keep-alive for \(hostUrl) failed: \(error.localizedDescription)")
                return .failure(error)
            case .failure(let code, let message):
                let text = "Keep-alive for \(hostUrl) failed. Code: \(code). \(message)"
                logger.error("\(text)")
                return .failure(RelayStringError(message: text, answeredStatus: Int(code)))
            }
        }
    }

    //MARK: Verify Relay Server
    static func verifyRelayServer(hostUrl: String,
                                  currentClientId: String,
                                  httpClient: RelayHTTPClient) async throws -> RelayAuthResult {
        // frameVersions is mandatory, camelCase, plural, and a query parameter rather
        // than a header so a cross-origin fetch adds no preflight. Omitting it is how a
        // pre-version-2 SDK identifies itself, and the relay answers 478.
        var route = "\(Discovery.endpoint)?frameVersions=\(Metadata.frameVersion)"
        if !currentClientId.isEmpty {
            let encoded = currentClientId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? currentClientId
            route += "&clientId=\(encoded)"
        }
        // A refresh carries the route header so it reaches the replica holding this
        // client's pair state; a first authentication has no client id to route on yet.
        let presented = try? Token.parse(currentClientId)
        let connectionModel = InternalConnectionModel(url: hostUrl,
                                                      method: RelayMethod.GET,
                                                      route: route,
                                                      payload: Data(),
                                                      contentType: "application/json; charset=utf-8",
                                                      requestHeaders: routeHeaders(presented))
        
        // Verify this is a valid MTE Relay server and acquire a clientId
        let callResult = await PairingHelper.call(connectionModel: connectionModel, httpClient: httpClient)
        switch callResult {

        case .passThrough(let error):
            logger.error("Relay server verification failed: \(error.localizedDescription)")
            throw error

        case .failure(let code, let message):
            let errorMessage = "Relay server verification failed. Error Code: \(code). Error Message: \(message)"
            logger.error("\(errorMessage)")
            throw RelayStringError(message: errorMessage, answeredStatus: Int(code))

        case .success(let data, _):
            do {
                return try readAuthResponse(data)
            } catch {
                let errorMessage = "Unable to decode relay auth response. Error: \(error.localizedDescription)"
                logger.error("\(errorMessage)")
                throw errorMessage.relayError
            }
        }
    }
    
    private static func pair(hostUrl: String,
                             clientId: String,
                             pairDictionary: [String : Pair],
                             mteHelper: MteHelper,
                             httpClient: RelayHTTPClient,
                             token: Token?) async throws {
        let profile = MteProfileSource.profile
        guard !profile.probeFailed else {
            // The probe runs two MKE encodes; failing it means the MTE library did not
            // load or was never licensed. Such a profile matches no relay, so pairing
            // would answer 490 profile_mismatch -- a message that sends the reader to the
            // relay's configuration rather than to the library that is actually missing.
            throw "This client's MTE probe did not run, so it cannot pair with any relay. The usual causes are a library that was never licensed and an ABI the app did not bundle. Profile: \(profile.text)".relayError
        }

        var pairingRequestArray = [PairingRequest]()
        for pair in pairDictionary {
            let pairKeys = PairingRequest(
                pairId: pair.value.pairId.text,
                // Kyber public keys are standard base64 WITH padding; the pair id and the
                // token in the same object are base64url without it. Mixing the two is
                // silent on both sides until a decode fails.
                encoderPublicKey: bytesToB64Str(publicKey: &pair.value.encMyPublicKey),
                encoderPersonalizationStr: pair.value.encPersStr,
                decoderPublicKey: bytesToB64Str(publicKey: &pair.value.decMyPublicKey),
                decoderPersonalizationStr: pair.value.decPersStr,
                mteProfile: profile.text,
                kyberStrength: MteProfileSource.kyberStrength,
                frameVersion: Metadata.frameVersion)
            pairingRequestArray.append(pairKeys)
        }
        let envelope = PairingRequestEnvelope(clientId: clientId,
                              pairs: pairingRequestArray)
        let payload = try JSONEncoder().encode(envelope)
        let connectionModel = InternalConnectionModel(url: hostUrl,
                                                           method:  RelayMethod.POST,
                                                           route: Discovery.pairEndpoint,
                                                           payload: payload,
                                                           contentType: "application/json; charset=utf-8",
                                                           requestHeaders: routeHeaders(token))
        // Make pairing call
        let callResult = await PairingHelper.call(connectionModel: connectionModel, httpClient: httpClient)
        switch callResult {

        case .passThrough(let error):
            logger.error("Pairing request failed: \(error.localizedDescription)")
            throw error

        case .failure(let code, let message):
            let errorMessage = "Pairing Request returned failure. Error Code: \(code). Error Message: \(message)"
            logger.error("\(errorMessage)")
            throw RelayStringError(message: errorMessage, answeredStatus: Int(code))
            
        case .success(let data, _):
            logger.info("Pairing request with \(hostUrl) was successful! ClientId is \(clientId)")
            do {
                let response = try JSONDecoder().decode([PairingResponse].self, from: data)
                // Every pair asked for must come back, and nothing else. An unknown id used to
                // log and return as though pairing had succeeded, leaving every pair after it
                // without an encoder; a missing one went unnoticed until its first request.
                let answered = Set(response.map(\.pairId))
                if let unknown = answered.first(where: { pairDictionary[$0] == nil }) {
                    throw "the relay answered pair \(unknown), which this client did not request".relayError
                }
                if let missing = pairDictionary.keys.first(where: { !answered.contains($0) }) {
                    throw "the relay did not answer pair \(missing)".relayError
                }
                for p in response {
                    guard let pair = pairDictionary[p.pairId] else { continue }
                    logger.info("Server returned Pair Id \(pair.pairId)")
                    // The nonce is used verbatim. The server clears the most significant
                    // bit at generation and sends that exact value, so the wire value and
                    // the value handed to setNonce are the same on both sides. A mask used
                    // to live on this line; masking or otherwise transforming the nonce
                    // here is a protocol violation even when it is harmless against a
                    // compliant server.
                    guard let encNonce = UInt64(p.decoderNonce),
                          let decNonce = UInt64(p.encoderNonce) else {
                        throw "malformed nonce in pair response".relayError
                    }
                    pair.encPeerEncryptedSecret = try b64StrToBytes(publicKeyStr: p.decoderSecret)
                    pair.encNonce = encNonce
                    pair.decPeerEncryptedSecret = try b64StrToBytes(publicKeyStr: p.encoderSecret)
                    pair.decNonce = decNonce
                    try pair.createEncoderAndDecoder()
                }
            } catch {
                let errorMessage = "Pairing Request Error: \(error.localizedDescription)"
                logger.error("\(errorMessage)")
                throw errorMessage.relayError
            }
        }
    }
    
    private static func bytesToB64Str(publicKey: inout [UInt8]) -> String {
        return Data(publicKey).base64EncodedString()
    }
    
    /// A secret that is not base64 is a malformed answer, not an empty secret. Returning an
    /// empty array let pairing carry on to an encoder built from nothing.
    private static func b64StrToBytes(publicKeyStr: String) throws -> [UInt8] {
        guard let pkData = Data(base64Encoded: publicKeyStr), !pkData.isEmpty else {
            throw "the relay's pair response carried a secret that is not base64".relayError
        }
        return [UInt8](pkData)
    }
    
    
    /// Why the relay refused, in the words the relay used.
    ///
    /// A relay-generated refusal carries `X-MTE-Relay-Error: <code> <reason>`, and the reason
    /// is the part that decides what to do -- 490 `pair_limit` and 490 `profile_mismatch` are
    /// the same status and nothing like the same problem. This used to report the response
    /// body alone, which on the control plane is often empty or an ERROR frame, so a refusal
    /// arrived as "No Response Message from the Server": a message that says nothing and
    /// points nowhere.
    private static func refusal(_ response: HTTPURLResponse, _ data: Data) -> String {
        // Qualified so it reads as the wire registry's error, not one of this module's.
        let header = response.value(forHTTPHeaderField: RelayWire.RelayError.header)
            .flatMap(RelayWire.RelayError.parseHeader)
        // Text only. A refusal body may be an ERROR frame, and decoding those bytes as UTF-8
        // yields noise rather than an explanation.
        let body = String(data: data, encoding: .utf8)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }

        switch (header, body) {
        case (.some(let error), .some(let body)):
            return "\(error.code) \(error.reason): \(body)"
        case (.some(let error), .none):
            return "\(error.code) \(error.reason)"
        case (.none, .some(let body)):
            return body
        case (.none, .none):
            return "the relay refused with HTTP \(response.statusCode) and said nothing further"
        }
    }

    // MARK: Network Call
    static func call(connectionModel: InternalConnectionModel,
                     httpClient: RelayHTTPClient) async -> RelayApiResult<Data> {
        let url = URL(string: String(format: "%@%@", connectionModel.url, connectionModel.route))
        var request = URLRequest(url: url!)
        request.httpMethod = connectionModel.method
        request.httpBody = connectionModel.payload
        request.setValue(connectionModel.contentType, forHTTPHeaderField: "Content-Type")
        for (name, value) in connectionModel.requestHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        do {
            let (data, response) = try await httpClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                return RelayApiResult.failure(code: RelayConstants.RC_NO_RESPONSE,
                                              message: "No Response")
            }
            let statusCode = httpResponse.statusCode
            guard 200...226 ~= statusCode else {
                if let refused = certificateRefusal(httpResponse, data) {
                    return .passThrough(refused)
                }
                return RelayApiResult.failure(code: String(statusCode),
                                              message: refusal(httpResponse, data))
            }
            // Lower-cased so a caller can look a name up without matching the server's
            // casing; HTTP header names are case-insensitive and servers differ.
            var responseHeaders = [String: String]()
            for (name, value) in httpResponse.allHeaderFields {
                if let name = name as? String, let value = value as? String {
                    responseHeaders[name.lowercased()] = value
                }
            }
            return RelayApiResult.success(data: data, headers: responseHeaders)
        } catch let error as RelayClientError where error.isTLSKind {
            return .passThrough(error)
        } catch {
            return RelayApiResult.failure(code: RelayConstants.RC_NO_RESPONSE,
                                          message: error.localizedDescription)
        }
    }

    /// A 484 refusing the client certificate, with the relay's message from its ERROR frame
    /// when the body carries one; nil for any other refusal.
    static func certificateRefusal(_ response: HTTPURLResponse, _ data: Data) -> RelayClientError? {
        guard let header = response.value(forHTTPHeaderField: RelayWire.RelayError.header)
            .flatMap(RelayWire.RelayError.parseHeader) else { return nil }
        return RelayClientError.certificateRefusal(code: header.code,
                                                   reason: header.reason,
                                                   serverMessage: errorFrameMessage(data))
    }

    private static func errorFrameMessage(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        guard let envelope = try? Envelope.read(bytes), envelope.kind == .error else { return nil }
        let end = Envelope.size + Int(envelope.length)
        guard bytes.count >= end else { return nil }
        return (try? ErrorFrame.read(Array(bytes[Envelope.size..<end])))?.message
    }
}
