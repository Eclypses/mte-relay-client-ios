import Foundation
import RelayWire

/// A frame the peer sent that this client will not treat as application data.
struct RelayProtocolError: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

/// A relay-generated ERROR frame, carrying the registry reason and its action.
struct RelayFramedError: Error, CustomStringConvertible {
    let error: ErrorFrame
    var description: String {
        "relay error \(error.code) \(error.reason): \(error.message)"
    }
}

/// The HTTP methods the method byte encodes. 255 defers to the metadata string.
enum RelayHttpMethod: String, CaseIterable {
    case get = "GET", post = "POST", put = "PUT", patch = "PATCH", delete = "DELETE"
    case head = "HEAD", options = "OPTIONS", trace = "TRACE", connect = "CONNECT"

    var wireValue: UInt8 {
        UInt8(RelayHttpMethod.allCases.firstIndex(of: self)!)
    }

    static func named(_ name: String) -> RelayHttpMethod? {
        RelayHttpMethod(rawValue: name.uppercased())
    }
}

/// What the relay answered: the status and the origin's headers, before any body.
struct RelayResponseHead {
    let status: Int
    let headers: [String: [String]]
    /// END on the RESPONSE: HTTP itself says this response has no body.
    let end: Bool
}

/// Assembles the HTTP request body: one REQUEST, then zero or more DATA.
///
/// Section 9 maps an HTTP relay call to `POST /` with `application/octet-stream` and
/// `Accept-Encoding: identity`. Everything else -- method, path, headers -- moves inside
/// the encoded metadata, which is the point: the plain hop carries no description of the
/// request it is carrying.
///
/// **This type performs no codec operation.** It produces the plaintext to encode and
/// assembles the frame around whatever ciphertext comes back, and the caller runs the
/// encode. That is not ceremony: encoding is async here and belongs to a specific pair,
/// and one codec operation per REQUEST and per DATA is a count the relay's decoder keeps
/// in step with. Hiding the operations inside the assembler would put the thing that must
/// be counted somewhere nobody counts it.
struct RelayFrameWriter {

    /// Room for the MKE header and MAC block, with margin.
    private static let mkeOverhead = 512

    let mteType: MteType
    let maxFrameBytes: Int

    /// The largest application chunk that fits one frame.
    ///
    /// Standard MTE expands a plaintext of n bytes to 8n plus 4, so a type 0 sender has to
    /// bound its chunk far lower than an MKE one -- the spec gives `(maxFrameBytes - 16) / 8`.
    /// MKE adds a fixed overhead instead, so it can nearly fill the frame.
    var maxChunkBytes: Int {
        switch mteType {
        case .mte: return max(1, (maxFrameBytes - 16) / 8)
        // One byte of the plaintext is the bound flags byte.
        case .mke: return max(1, maxFrameBytes - Envelope.size - RelayFrameWriter.mkeOverhead - 1)
        }
    }

    /// The canonical metadata for a request, and the method byte that must agree with it.
    ///
    /// 255 means "the metadata string is authoritative". Sending a method byte that
    /// disagrees with the string is 483 header_mismatch, so the two come from one call.
    func requestMetadata(
        method: String,
        route: String,
        headers: [String: [String]]
    ) throws -> (plaintext: [UInt8], methodByte: UInt8) {
        let known = RelayHttpMethod.named(method)

        // Section 8.1: the member is path plus query with NO leading slash. Emitting one
        // is 482 metadata_invalid on every single request -- a client that never works --
        // so the writer's rule is applied here rather than left to the caller.
        var member = route
        if member.hasPrefix("/") { member.removeFirst() }
        try Path.write(member)

        var metadata: [String: JsonValue] = [
            "v": .number(String(Metadata.frameVersion)),
            "method": .string(known?.rawValue ?? method.uppercased()),
            "path": .string(member),
        ]
        if !headers.isEmpty {
            try headers.keys.forEach(RelayFrameWriter.requireValidHeaderName)
            metadata["headers"] = headersJson(headers)
        }

        // Canonicalized before the encode call, and the size checked before it too.
        // Encoding and then refusing would leave this encoder one operation ahead of the
        // relay's decoder -- a worse failure than the one being reported.
        let canonical = try Metadata.canonicalize(Json.canonical(JsonObject(metadata)))
        return (Array(canonical.utf8), known?.wireValue ?? RequestFrame.methodExtended)
    }

    /// RFC 7230 `token` characters -- the only ones legal in a header field name.
    private static let headerNameTokenCharacters = Set(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-.^_`|~")

    /// Rejects a header name that is not an RFC 7230 token, naming it.
    ///
    /// These names are carried inside the encrypted metadata and set on the relay's *upstream*
    /// request, so an invalid one is invisible on this side. `URLRequest` accepts any name, and
    /// the Android demo app once shipped `"Content-Transfer-Encoding:"` -- one trailing colon --
    /// so that every file upload failed looking exactly like a relay outage. The codec would
    /// also refuse it, but as a metadata error that does not say which header or why.
    static func requireValidHeaderName(_ name: String) throws {
        guard !name.isEmpty, name.allSatisfy({ headerNameTokenCharacters.contains($0) }) else {
            throw RelayClientError.invalidHeaderName(name)
        }
    }

    /// Assembles the REQUEST frame around already-encoded metadata.
    ///
    /// - Parameter end: no DATA follows. Set it for a request with no body: a request
    ///   whose body ends without END is 477 `eof_before_end`, which poisons the pair.
    func requestFrame(
        methodByte: UInt8,
        pairId: PairId,
        token: Token,
        encodedMetadata: [UInt8],
        end: Bool
    ) throws -> [UInt8] {
        let payload = RequestFrame(
            mteType: mteType,
            methodByte: methodByte,
            pairId: pairId.raw,
            token: token.raw,
            metadata: encodedMetadata
        ).bytes
        return try frame(kind: .request, flags: end ? Envelope.flagEnd : 0, payload: payload)
    }

    /// The plaintext for one DATA frame, and the flags it is bound to.
    ///
    /// The plaintext is the flags byte followed by the application bytes, which is what
    /// binds END into the ciphertext: without it an on-path party could append an
    /// unauthenticated empty END frame and turn a truncated body into a clean completion.
    ///
    /// A direction that ends with no application bytes still sends a DATA whose plaintext
    /// is the flags byte alone -- not a length 0 frame, which performs no operation and
    /// therefore binds nothing.
    func dataPlaintext(_ app: [UInt8], end: Bool) -> (plaintext: [UInt8], flags: UInt8) {
        let flags: UInt8 = end ? Envelope.flagEnd : 0
        return (DataPlaintext.build(flags: flags, app: app), flags)
    }

    /// Assembles the DATA frame around already-encoded bytes.
    func dataFrame(encoded: [UInt8], flags: UInt8) throws -> [UInt8] {
        try frame(kind: .data, flags: flags, payload: encoded)
    }

    private func frame(kind: Kind, flags: UInt8, payload: [UInt8]) throws -> [UInt8] {
        guard payload.count + Envelope.size <= maxFrameBytes else {
            throw RelayProtocolError("""
                frame is \(payload.count + Envelope.size) bytes, over the relay's \
                maxFrameBytes of \(maxFrameBytes)
                """)
        }
        return Envelope(kind: kind, flags: flags, length: UInt32(payload.count)).bytes + payload
    }

    private func headersJson(_ headers: [String: [String]]) -> JsonValue {
        var out = [String: JsonValue]()
        for (name, values) in headers where !values.isEmpty {
            // Lowercase on the wire in both directions; Metadata refuses an uppercase name
            // rather than folding it, so the fold happens here where the caller's casing
            // is. HTTP header names are case-insensitive, so nothing downstream can tell.
            let key = name.lowercased()
            // A single value is a string and a repeated one an array. The array is what
            // keeps every set-cookie through a MAR chain, which a flat map could not.
            out[key] = values.count == 1 ? .string(values[0]) : .array(values.map { .string($0) })
        }
        return .object(JsonObject(out))
    }
}

/// One frame read from a response body.
enum RelayFrameEvent {
    /// Application bytes. `end` marks the last DATA in this direction.
    case data(bytes: [UInt8], end: Bool)
    /// The body ended cleanly after an END frame.
    case complete
}

/// Reads the HTTP response body: one RESPONSE, then zero or more DATA.
///
/// The response is chunked and never declares `Content-Length`, so the reader is driven by
/// the frames and not by a length. Section 5: "a response or message that is not a valid
/// frame is a transport error, never application data, whatever the HTTP status or content
/// type says" -- which is what makes a captive portal or a WAF block fail here rather than
/// reach the caller as a body.
///
/// Fed incrementally, because the streaming paths receive bytes as they arrive: `append`
/// adds what came in and `next` yields whatever whole frames that completed.
final class RelayFrameReader {

    private let decode: ([UInt8]) throws -> [UInt8]
    private let maxFrameBytes: Int
    private var buffer = [UInt8]()
    /// Where the unread bytes start. Taking a frame advances this rather than removing the
    /// frame from the front of the array, which moved every byte behind it: on a large
    /// response that arrives faster than it is read, each frame cost a copy of the backlog.
    private var readIndex = 0
    private var sawResponse = false
    private var sawEnd = false

    init(decode: @escaping ([UInt8]) throws -> [UInt8], maxFrameBytes: Int) {
        self.decode = decode
        self.maxFrameBytes = maxFrameBytes
    }

    func append(_ bytes: [UInt8]) {
        // Reclaim the consumed prefix once it is most of the array, so the buffer stays
        // bounded by what is unread plus one frame rather than by the whole response.
        if readIndex > 0 && readIndex >= buffer.count / 2 {
            buffer.removeFirst(readIndex)
            readIndex = 0
        }
        buffer.append(contentsOf: bytes)
    }

    /// Reads the RESPONSE frame once enough bytes have arrived, or nil while still short.
    /// Throws on an ERROR frame in its place.
    func readResponse() throws -> RelayResponseHead? {
        guard !sawResponse, let frame = try takeFrame() else { return nil }

        if frame.envelope.kind == .error {
            throw RelayFramedError(error: try ErrorFrame.read(frame.payload))
        }
        guard frame.envelope.kind == .response else {
            throw RelayProtocolError("expected RESPONSE, got \(frame.envelope.kind)")
        }

        let response = try ResponseFrame.read(frame.payload)
        let metadata = try Json.parseObject(String(decoding: try decode(response.metadata), as: UTF8.self))

        // `v` and `status` are required inside the metadata and must equal the envelope
        // version and the plaintext status. The status appears twice precisely so a
        // rewritten plaintext one can be caught.
        let declaredVersion = metadata["v"]?.numberText.flatMap(Int.init)
        guard declaredVersion == Metadata.frameVersion else {
            throw RelayProtocolError("""
                response metadata says v=\(declaredVersion.map(String.init) ?? "nil"), \
                envelope says \(Metadata.frameVersion)
                """)
        }
        let declaredStatus = metadata["status"]?.numberText.flatMap(Int.init)
        guard declaredStatus == response.status else {
            throw RelayProtocolError("""
                response metadata says status \(declaredStatus.map(String.init) ?? "nil"), \
                frame says \(response.status)
                """)
        }

        sawResponse = true
        sawEnd = frame.envelope.isEnd
        return RelayResponseHead(
            status: response.status,
            headers: readHeaders(metadata),
            end: frame.envelope.isEnd
        )
    }

    /// Reads the next body frame, or nil while still short of a whole one.
    func next() throws -> RelayFrameEvent? {
        if sawEnd { return .complete }
        guard let frame = try takeFrame() else { return nil }

        switch frame.envelope.kind {
        case .error: throw RelayFramedError(error: try ErrorFrame.read(frame.payload))
        case .data: break
        default: throw RelayProtocolError("expected DATA, got \(frame.envelope.kind)")
        }

        sawEnd = frame.envelope.isEnd

        // Length 0 performs no operation, so its flags are bound into nothing and an
        // on-path party could set them freely. Section 4 (E2) requires it to carry no
        // flags at all; decoding it would also cost an operation the relay never spent.
        if frame.envelope.length == 0 {
            guard frame.envelope.flags == 0 else {
                throw RelayProtocolError("a length 0 DATA carried flags \(frame.envelope.flags)")
            }
            return .data(bytes: [], end: false)
        }

        let app = try DataPlaintext.split(try decode(frame.payload),
                                          envelopeFlags: frame.envelope.flags)
        return .data(bytes: app, end: frame.envelope.isEnd)
    }

    /// A clean end of stream is only clean after END. EOF before it is 477
    /// `eof_before_end`: the relay treats the same condition on a request body as a
    /// poisoned pair, so the client refuses rather than handing a truncated body to the
    /// caller as complete.
    func finish() throws {
        guard sawEnd else {
            throw RelayProtocolError("""
                the response body ended before a frame with END; the body is truncated \
                (eof_before_end)
                """)
        }
    }

    private func readHeaders(_ metadata: JsonObject) -> [String: [String]] {
        guard let headers = metadata["headers"]?.objectValue else { return [:] }
        var out = [String: [String]]()
        for (name, value) in headers.members {
            if let s = value.stringValue {
                out[name] = [s]
            } else if let items = value.arrayValue {
                out[name] = items.compactMap(\.stringValue)
            }
        }
        return out
    }

    private func takeFrame() throws -> (envelope: Envelope, payload: [UInt8])? {
        let unread = buffer.count - readIndex
        guard unread >= Envelope.size else { return nil }

        let envelope: Envelope
        do {
            envelope = try Envelope.read(buffer, at: readIndex)
        } catch let e as WireError {
            throw RelayProtocolError("not a frame version 2 response: \(e)")
        }
        guard Int(envelope.length) + Envelope.size <= maxFrameBytes else {
            throw RelayProtocolError("""
                the relay sent a \(Int(envelope.length) + Envelope.size) byte frame, over \
                the maxFrameBytes of \(maxFrameBytes) it advertised
                """)
        }

        let total = Envelope.size + Int(envelope.length)
        guard unread >= total else { return nil }
        let payload = Array(buffer[(readIndex + Envelope.size)..<(readIndex + total)])
        readIndex += total
        return (envelope, payload)
    }
}
