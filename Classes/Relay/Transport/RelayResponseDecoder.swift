import Foundation
import RelayWire

struct RelayResponseDecoder {

    /// Reads a buffered relay response: one RESPONSE frame, then zero or more DATA.
    ///
    /// Two things changed with frame v2 and both are load-bearing.
    ///
    /// A body that is not a valid frame is no longer passed through to the caller. Section
    /// 5 is explicit: "a response or message that is not a valid frame is a transport
    /// error, never application data, whatever the HTTP status or content type says". The
    /// previous behaviour handed a captive portal's HTML or a WAF block page to the caller
    /// as though the origin had sent it.
    ///
    /// A status the *origin* returned is not a relay failure either. Only a
    /// relay-generated refusal -- an HTTP status outside 2xx, carrying an ERROR frame and
    /// the `X-MTE-Relay-Error` header -- fails a request. Keying on the framed status
    /// would burn a shared pair on every upstream 404 and throw away the body the caller
    /// asked for.
    func decode(relayResponse: HTTPURLResponse,
                relayPayload: Data,
                responseURL: URL,
                requestPairId: String,
                maxFrameBytes: Int,
                mteHelper: MteHelper) throws -> (Data, URLResponse) {
        // A relay-generated failure carries an ERROR frame as its whole body, and the same
        // code and reason in the header. There is no RESPONSE in front of it.
        if !(200...299).contains(relayResponse.statusCode) {
            throw relayError(from: relayResponse, payload: relayPayload)
        }

        let reader = RelayFrameReader(
            decode: { [mteHelper] encoded in
                try mteHelper.decode(pairId: requestPairId, encoded: encoded).decodedBytes
            },
            maxFrameBytes: maxFrameBytes
        )
        reader.append(relayPayload.bytes)

        guard let head = try reader.readResponse() else {
            throw RelayClientError.invalidRelayResponse
        }

        var body = [UInt8]()
        while true {
            guard let event = try reader.next() else { break }
            guard case .data(let bytes, let end) = event else { break }
            body.append(contentsOf: bytes)
            if end { break }
        }
        // A clean end of stream is only clean after END; anything else is a truncated body
        // and must not reach the caller as a complete one.
        try reader.finish()

        // The caller's URL and the same hop/frame merge as every other path, so a Set-Cookie
        // the relay hoisted onto the real response reaches an upload's caller too.
        let hopHeaders = relayResponse.allHeaderFields as? [String: String] ?? [:]
        guard let appResponse = HTTPURLResponse(url: responseURL,
                                                statusCode: head.status,
                                                httpVersion: nil,
                                                headerFields: RelayHeaderPolicy.mergeResponseHeaders(
                                                    transport: hopHeaders,
                                                    frame: flatten(head.headers))) else {
            throw RelayClientError.invalidRelayResponse
        }
        return (Data(body), appResponse)
    }

    /// Turns a relay refusal into an error carrying the registry reason.
    ///
    /// The reason is what behaviour keys on. `475 invalid_token` means re-authenticate and
    /// `475 unknown_key` means stop and page someone; both are 475, and a client reading
    /// only the status retries the second one until its rate limit is gone.
    ///
    /// The header is the second carrier of what the ERROR frame body says, and the one
    /// that survives a proxy replacing the body -- so it is read first, and the body is a
    /// fallback.
    private func relayError(from response: HTTPURLResponse, payload: Data) -> Error {
        let headerValue = response.allHeaderFields
            .first { ($0.key as? String)?.lowercased() == RelayWire.RelayError.header.lowercased() }?
            .value as? String

        if let headerValue, let parsed = RelayWire.RelayError.parseHeader(headerValue) {
            return RelayFramedError(error: ErrorFrame(code: parsed.code,
                                                      reason: parsed.reason,
                                                      message: parsed.message))
        }
        // No header: try the body, which carries the same pair.
        if let frame = try? errorFrame(in: payload.bytes) {
            return RelayFramedError(error: frame)
        }
        // Neither: an intermediary answered, or a relay too old to send one. Nothing is
        // known about the pair, so the code alone decides and it decides "surface".
        return RelayFramedError(error: ErrorFrame(code: response.statusCode, reason: "internal"))
    }

    private func errorFrame(in bytes: [UInt8]) throws -> ErrorFrame {
        let envelope = try Envelope.read(bytes)
        guard envelope.kind == .error else {
            throw RelayProtocolError("expected an ERROR frame, got \(envelope.kind)")
        }
        let end = Envelope.size + Int(envelope.length)
        guard bytes.count >= end else {
            throw RelayProtocolError("truncated ERROR frame")
        }
        return try ErrorFrame.read(Array(bytes[Envelope.size..<end]))
    }

    /// Joined with a comma rather than dropped, because `HTTPURLResponse` holds one value per
    /// name. That is the RFC 9110 equivalence for every header except `set-cookie`, which the
    /// relay moves onto the real HTTP response only when `forwardBrowserCookies` is on; with
    /// it off, repeated cookies arrive here comma-joined, the form `HTTPCookie.cookies(
    /// withResponseHeaderFields:for:)` parses back into separate cookies.
    private func flatten(_ headers: [String: [String]]) -> [String: String] {
        headers.mapValues { $0.joined(separator: ", ") }
    }
}
