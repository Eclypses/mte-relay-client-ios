import Foundation
import RelayWire

struct RelayPreparedRequest {
    let pairId: PairId
    var request: URLRequest
    let bodyBytes: [UInt8]
    let shouldEncodeBody: Bool
}

/// All information needed to start a chunked-streaming upload.
///
/// `requestFrame` is the whole REQUEST frame. The body follows it as DATA frames, each one
/// a complete codec operation, which is the change from the previous generation: there the
/// preamble ended mid-frame and the ciphertext of one long encryption was appended raw.
struct RelayStreamingPlan {
    let pairId: PairId
    let proxyURL: URL
    /// The complete REQUEST frame, without END: DATA frames follow it.
    let requestFrame: [UInt8]
    let originalContentLength: Int
    let method: String
    /// Headers the caller asked to leave unencrypted; applied to the outbound relay
    /// request by whoever builds it for this plan.
    let plaintextHeaders: [String: String]
    /// The frame writer bound to this upload's pair, for building the DATA frames.
    let writer: RelayFrameWriter
    /// `X-MTE-Relay-Route`: the client id hex, one value for the client's life.
    let routeValue: String
    /// The URL the caller asked for, which the response they receive carries.
    let callerURL: URL?
}

enum RelayBodyEncodingStrategy {
    case detectFromRequestBody
    case forceEncoded
    case forceUnencoded
}

struct RelayRequestBuilder {
    private let logger = PackageLogger.makeLogger(for: RelayRequestBuilder.self)

    /// Builds the whole request body: one REQUEST frame, then the body as DATA frames.
    ///
    /// The codec operations happen here rather than inside the writer, and they are worth
    /// counting: one for the metadata, one per DATA frame. The relay's decoder counts the
    /// same, and a drift of one desynchronises the pair permanently -- with the symptom
    /// arriving on a later request rather than this one.
    func prepareRequest(origRequest: URLRequest,
                        pathnamePrefix: String?,
                        unencryptedHeaders: [String]?,
                        token: Token,
                        mteHelper: MteHelper,
                        bodyEncodingStrategy: RelayBodyEncodingStrategy,
                        discovery: Discovery) async throws -> RelayPreparedRequest {
        let proxyURL = try createProxyURL(origRequest: origRequest, pathnamePrefix: pathnamePrefix)
        let partition = RelayHeaderPolicy.split(
            headers: origRequest.allHTTPHeaderFields ?? [:],
            policy: try RelayHeaderPolicy.resolve(unencryptedHeaders))

        let writer = RelayFrameWriter(mteType: .mke, maxFrameBytes: discovery.maxFrameBytes)
        let method = origRequest.httpMethod ?? RelayMethod.GET

        let body: [UInt8]
        switch bodyEncodingStrategy {
        case .detectFromRequestBody, .forceEncoded:
            body = origRequest.httpBody?.bytes ?? []
        case .forceUnencoded:
            body = []
        }

        // The relay's cap applies to a framed body now. The previous generation exempted a
        // streamed upload via the frame's stream flag; frame v2 has no stream flag, so the
        // relay measures the whole body and refuses past the cap -- then stops reading,
        // while a client that went on writing would block until its own body timeout.
        //
        // The relay counts the decoded plaintext, so this compares the caller's body: exactly
        // at the cap passes, as it does there. The encrypted frame is larger and is not what
        // the relay counts.
        if let limit = discovery.maxRequestBodyBytes, limit > 0, body.count > limit {
            throw RelayClientError.requestTooLarge(sizeBytes: body.count,
                                                   limitBytes: limit,
                                                   measuring: RelayClientError.measuringBody)
        }

        let (metadataPlaintext, methodByte) = try writer.requestMetadata(
            method: method,
            route: pathAndQuery(of: origRequest),
            headers: partition.encrypted.mapValues { [$0] }
        )

        // One operation, and the one that picks the pair for this whole request.
        let encodedMetadata = try await mteHelper.encode(pairId: nil, bytes: metadataPlaintext)
        guard let pairIdText = encodedMetadata.pairId else {
            throw RelayClientError.requestPreparationFailed
        }
        let pairId = try PairId.parse(pairIdText)

        var frames = try writer.requestFrame(methodByte: methodByte,
                                             pairId: pairId,
                                             token: token,
                                             encodedMetadata: encodedMetadata.encodedBytes,
                                             end: body.isEmpty)

        // Split at the relay's own frame bound rather than sent whole: a body over
        // maxFrameBytes is 481 frame_too_large, and the limit is on the frame, not on the
        // caller's bytes.
        if !body.isEmpty {
            let chunk = writer.maxChunkBytes
            var offset = 0
            while offset < body.count {
                let next = min(offset + chunk, body.count)
                let (plaintext, flags) = writer.dataPlaintext(Array(body[offset..<next]),
                                                              end: next == body.count)
                let encoded = try await mteHelper.encode(pairId: pairIdText, bytes: plaintext)
                frames += try writer.dataFrame(encoded: encoded.encodedBytes, flags: flags)
                offset = next
            }
        }

        var relayRequest = URLRequest(url: proxyURL)
        relayRequest.httpMethod = RelayMethod.POST
        relayRequest.httpBody = Data(frames)
        relayRequest.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        // The relay reads the frame itself, not a decompressed view of it.
        relayRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        RelayHeaderPolicy.applyPlaintext(partition.plaintext, to: &relayRequest)
        applyRoute(token, to: &relayRequest)

        return RelayPreparedRequest(pairId: pairId,
                                    request: relayRequest,
                                    bodyBytes: [],
                                    shouldEncodeBody: false)
    }

    /// Prepares a streaming upload: the REQUEST frame, and the writer the caller uses to
    /// turn each body chunk into a DATA frame.
    func prepareStreamingRequest(origRequest: URLRequest,
                                 pathnamePrefix: String?,
                                 unencryptedHeaders: [String]?,
                                 token: Token,
                                 mteHelper: MteHelper,
                                 discovery: Discovery) async throws -> RelayStreamingPlan {
        let proxyURL = try createProxyURL(origRequest: origRequest, pathnamePrefix: pathnamePrefix)
        let partition = RelayHeaderPolicy.split(
            headers: origRequest.allHTTPHeaderFields ?? [:],
            policy: try RelayHeaderPolicy.resolve(unencryptedHeaders))

        let writer = RelayFrameWriter(mteType: .mke, maxFrameBytes: discovery.maxFrameBytes)
        let method = origRequest.httpMethod ?? RelayMethod.POST

        let originalContentLength = origRequest.value(forHTTPHeaderField: "Content-Length")
            .flatMap(Int.init) ?? origRequest.httpBody?.count ?? 0

        // The cap applies to a streamed upload now; see prepareRequest. Checking the
        // declared length here turns what would otherwise be a hang -- the relay stops
        // reading, the client keeps writing -- into an immediate refusal naming both
        // numbers. It does not make large uploads work: that needs the relay's
        // MAX_REQUEST_BODY_MIB raised.
        if let limit = discovery.maxRequestBodyBytes, limit > 0, originalContentLength > limit {
            throw RelayClientError.requestTooLarge(sizeBytes: originalContentLength,
                                                   limitBytes: limit,
                                                   measuring: RelayClientError.measuringBody)
        }

        let (metadataPlaintext, methodByte) = try writer.requestMetadata(
            method: method,
            route: pathAndQuery(of: origRequest),
            headers: partition.encrypted.mapValues { [$0] }
        )

        let encodedMetadata = try await mteHelper.encode(pairId: nil, bytes: metadataPlaintext)
        guard let pairIdText = encodedMetadata.pairId else {
            throw RelayClientError.requestPreparationFailed
        }
        let pairId = try PairId.parse(pairIdText)

        // No END: DATA frames follow. A request body that ends without one is 477
        // eof_before_end, which poisons the pair on the relay's side.
        let requestFrame = try writer.requestFrame(methodByte: methodByte,
                                                   pairId: pairId,
                                                   token: token,
                                                   encodedMetadata: encodedMetadata.encodedBytes,
                                                   end: false)

        return RelayStreamingPlan(pairId: pairId,
                                  proxyURL: proxyURL,
                                  requestFrame: requestFrame,
                                  originalContentLength: originalContentLength,
                                  method: method,
                                  plaintextHeaders: partition.plaintext,
                                  writer: writer,
                                  routeValue: token.clientIdHex,
                                  callerURL: origRequest.url)
    }

    /// The `path` member's source: path plus query, exactly as the caller sent it. The
    /// writer strips the leading slash and validates the grammar.
    ///
    /// Percent-encoded, as section 8.1 requires: the escaped path as sent, never one rebuilt
    /// from a decoded path. `URL.path` decodes, so `/files/a%2Fb` reached the origin as
    /// `/files/a/b`, a different resource; and it drops a trailing slash, so `/users/`
    /// arrived as `/users`.
    func pathAndQuery(of request: URLRequest) -> String {
        guard let url = request.url else { return "" }
        var out = url.path(percentEncoded: true)
        if let query = url.query(percentEncoded: true), !query.isEmpty { out += "?\(query)" }
        return out
    }

    /// `X-MTE-Relay-Route: <client id hex>`, one value for the client's life.
    ///
    /// The previous generation sent the PAIR id here -- a different value per request,
    /// which scattered one client's pairs across replicas. That is the opposite of what a
    /// consistent hash in front of a multi-replica relay is for, and unworkable under
    /// owner mode where a client's pair state lives on one pod. The pair id no longer
    /// appears on the plain hop at all; it is inside the encrypted REQUEST frame.
    private func applyRoute(_ token: Token, to request: inout URLRequest) {
        request.setValue(token.clientIdHex, forHTTPHeaderField: Discovery.routeHeader)
    }

    private func createProxyURL(origRequest: URLRequest,
                                pathnamePrefix: String?) throws -> URL {
        guard let relayUrl = origRequest.url else {
            throw RelayClientError.invalidRequestURL
        }

        var components = URLComponents()
        components.scheme = relayUrl.scheme
        components.host = relayUrl.host
        components.port = relayUrl.port
        // Section 9's `POST /`, relative to where the relay is mounted: `/` at the root, and
        // `/relay/` under a prefix, which is the path a proxy routing on `/relay/` matches.
        components.path = RelayPathPrefix.normalized(pathnamePrefix) + "/"

        guard let newRelayPath = components.string, let newRelayURL = URL(string: newRelayPath) else {
            throw RelayClientError.requestPreparationFailed
        }
        return newRelayURL
    }
}

/// The path a relay is mounted under when a proxy serves it below the root of a host.
///
/// `pathnamePrefix` has meant this since 4.x: the framed request goes to `<origin>/<prefix>/`
/// and the control plane to `<origin>/<prefix>/api/...`, the prefix in the clear because the
/// proxy routes on it, and the request's own path is what gets encrypted.
enum RelayPathPrefix {
    /// `relay`, `/relay`, `relay/` and `/relay/` all mean `/relay`; nil or blank means none.
    ///
    /// One spelling per mount matters because the result keys the host: two spellings of one
    /// prefix were two hosts, each pairing its own pool and client id with the same relay.
    static func normalized(_ pathnamePrefix: String?) -> String {
        let trimmed = (pathnamePrefix ?? "")
            .trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? "" : "/" + trimmed
    }

}
