import Foundation

/// A validated `unencryptedHeaders` list.
///
/// Mirrors `UnencryptedHeaderPolicy` in the browser SDK so the two behave the same and
/// read the same. `all` is the `["*"]` wildcard; `names` is empty when `all` is true.
struct UnencryptedHeaderPolicy {
    let all: Bool
    let names: Set<String>

    static let encryptEverything = UnencryptedHeaderPolicy(all: false, names: [])
}

/// The split of a caller's headers into the two channels available to a relayed request.
///
/// - `encrypted` travels inside the encrypted request metadata. The relay server decrypts
///   it and forwards those headers to the origin.
/// - `plaintext` travels as ordinary headers on the client → relay hop, where
///   infrastructure between the two (an API gateway, load balancer, WAF, tracing
///   collector) can read them.
struct RelayHeaderPartition {
    let encrypted: [String: String]
    let plaintext: [String: String]
}

enum RelayHeaderPolicy {

    /// Names that are always encrypted and may never be listed in `unencryptedHeaders`.
    ///
    /// `content-type` and `x-mte-relay-route` match the browser SDK. `host` and
    /// `content-length` are platform additions: the Fetch standard forbids a browser caller
    /// from setting either at all, while `URLSession` and `OkHttp` will set both — a plain
    /// `Host` would aim the relay hop at the wrong vhost, and a plain `Content-Length`
    /// would describe the caller's body rather than the frame. The set matches Android's.
    static let reserved: Set<String> = [
        "content-type",
        "content-length",
        "host",
        // The relay's sticky-session routing token. The server routes on whatever value
        // arrives, so a caller must not be able to put one on the wire -- the SDK owns this
        // header and sets it itself.
        "x-mte-relay-route",
        // Marks a request as coming from a relay acting as a client, and a relay that sees
        // it skips the cookie merge for that request. A caller who set it would silently
        // lose cookie forwarding for their own traffic. Only a relay ever sends it.
        "x-mte-relay-client",
    ]

    /// Connection-scoped headers (RFC 7230 §6.1). They describe a single transport hop,
    /// not the message, so they are never copied from the caller's request onto the relay
    /// hop: the caller's `Transfer-Encoding` or `Connection` says nothing about the frame
    /// we are actually sending. Every proxy strips and regenerates these, so no
    /// application semantics are lost.
    static let connectionScoped: Set<String> = [
        "connection",
        "proxy-connection",
        "keep-alive",
        "te",
        "trailer",
        "transfer-encoding",
        "upgrade",
        "proxy-authenticate",
        "proxy-authorization",
    ]

    /// RFC 7230 token characters, minus uppercase — names are lowercased before checking.
    private static let headerTokenCharacters =
        Set("!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyz")

    /// Validates and normalises a caller's `unencryptedHeaders` list.
    ///
    /// Every failure throws rather than being silently dropped. The list is a security
    /// instruction: a caller who misspells a name and gets no signal believes a header is
    /// exposed for a gateway to read when it is not, and learns otherwise in production.
    ///
    /// Rules are applied in the same order as the browser SDK, so the two SDKs reach the
    /// same verdict on the same input.
    static func resolve(_ input: [String]?,
                        fieldName: String = "unencryptedHeaders") throws -> UnencryptedHeaderPolicy {
        guard let input else { return .encryptEverything }

        let normalized = input.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }

        if normalized.contains(where: { $0.isEmpty }) {
            throw RelayClientError.invalidConfiguration(
                "\(fieldName) must not contain empty names.")
        }

        if normalized.contains("*") {
            guard Set(normalized).count == 1 else {
                throw RelayClientError.invalidConfiguration(
                    "\(fieldName): \"*\" must be the only entry.")
            }
            return UnencryptedHeaderPolicy(all: true, names: [])
        }

        for name in normalized {
            guard name.allSatisfy({ headerTokenCharacters.contains($0) }) else {
                throw RelayClientError.invalidConfiguration(
                    "\(fieldName) contains an invalid header name: \(name).")
            }
            guard !reserved.contains(name) else {
                throw RelayClientError.invalidConfiguration(
                    "\(fieldName) must not list \(name); it is always encrypted.")
            }
        }

        return UnencryptedHeaderPolicy(all: false, names: Set(normalized))
    }

    /// Names listed inside a `Connection` header value are themselves connection-scoped
    /// for that message (RFC 7230 §6.1), so the set is per-request rather than fixed.
    static func connectionScopedNames(in headers: [String: String]) -> Set<String> {
        var names = connectionScoped
        for (name, value) in headers where name.lowercased() == "connection" {
            for token in value.split(separator: ",") {
                let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !trimmed.isEmpty { names.insert(trimmed) }
            }
        }
        return names
    }

    /// Splits `headers` according to an already-validated policy.
    ///
    /// Everything is encrypted by default. A header is sent in the clear only when the
    /// caller named it, so a header nobody thought about is protected rather than exposed —
    /// the failure mode of the whitelist this replaced.
    static func split(headers: [String: String],
                      policy: UnencryptedHeaderPolicy) -> RelayHeaderPartition {
        let hopByHop = connectionScopedNames(in: headers)

        var encrypted = [String: String]()
        var plaintext = [String: String]()

        for (name, value) in headers {
            let lowercased = name.lowercased()

            // Not the caller's to send on this hop, and not meaningful to the origin.
            if hopByHop.contains(lowercased) {
                continue
            }

            // The origin's body is rebuilt by the relay from the decrypted frame, so its
            // length is that body's length, not the caller's.
            if lowercased == "content-length" {
                continue
            }

            // The wildcard exposes everything eligible. It is not a way to turn encryption
            // off: a reserved name stays encrypted under it.
            if (policy.all || policy.names.contains(lowercased)) && !reserved.contains(lowercased) {
                plaintext[name] = value
            } else {
                encrypted[name] = value
            }
        }

        return RelayHeaderPartition(encrypted: encrypted, plaintext: plaintext)
    }

    /// Names the relay may place in the *encrypted* response headers that describe the relay
    /// rather than anything the origin sent, and so must never reach the caller.
    ///
    /// `set-cookie` is the defensive case: a v5 relay with the cookie feature moves it onto
    /// the real HTTP response, where `URLSession`'s cookie store takes it. One arriving inside
    /// the frame is from a relay that does not, and handing it up would present the caller
    /// with a cookie their cookie store has never seen and will not send back — a cookie that
    /// was apparently set and then silently ignored.
    static let relayOnlyResponseHeaders: Set<String> = [
        "set-cookie",
        // Names what the relay merged from the plain hop. The relay describing its own
        // behaviour, never anything the origin sent.
        "x-mte-plain-forwarded",
    ]

    /// The relay's per-request report of what it forwarded from the plain hop.
    static let plainForwardedHeader = "x-mte-plain-forwarded"

    /// Merges the hop's own response headers with the decrypted frame's, frame winning.
    ///
    /// The frame carries what the origin sent, so it wins any collision. The hop is included at
    /// all because a v5 relay deliberately moves some of the origin's response out of the frame
    /// onto the real response — `Set-Cookie` under `forward_browser_cookies` is the case that
    /// matters — and a caller who would have seen those headers without the relay should still
    /// see them.
    ///
    /// Two groups are excluded from the hop's half:
    ///
    /// - `x-mte-relay-*`, the relay talking to this client rather than anything the origin
    ///   sent. `X-MTE-Relay-Route` is echoed on every response, so without this the routing
    ///   token would surface to callers.
    /// - `Content-*`, which describes the frame: the type is always `application/octet-stream`
    ///   and the length is the encrypted frame's. The real ones are inside the frame, and
    ///   letting the hop's through would misdescribe the caller's own body whenever the origin
    ///   sent none.
    static func mergeResponseHeaders(transport: [String: String],
                                     frame: [String: String]) -> [String: String] {
        var merged = [String: String]()
        for (name, value) in transport {
            let lowercased = name.lowercased()
            if lowercased.hasPrefix(relayInternalHeaderPrefix) { continue }
            if lowercased.hasPrefix("content-") { continue }
            merged[name] = value
        }
        return merged.merging(frame) { _, fromFrame in fromFrame }
    }

    /// Headers the relay addresses to this client, never anything the origin sent.
    static let relayInternalHeaderPrefix = "x-mte-relay-"

    /// Removes ``relayOnlyResponseHeaders`` from a decoded frame's header dictionary.
    ///
    /// Applied to the frame's headers only. A `Set-Cookie` on the real HTTP response is
    /// ordinary and the caller would have seen it without the relay, so it stays.
    static func strippingRelayOnlyHeaders(_ headers: [String: String]) -> [String: String] {
        headers.filter { !relayOnlyResponseHeaders.contains($0.key.lowercased()) }
    }

    /// Applies the plaintext half to the outbound relay request without disturbing headers
    /// the frame has already set on it.
    ///
    /// This re-checks both reserved sets rather than trusting its input. `split` has
    /// already removed them, so the guard is redundant today — but the plaintext map is
    /// carried across a module boundary on `RelayStreamingPlan` as a bare dictionary, and
    /// any future producer that does not route through `split` would otherwise put
    /// connection-scoped headers straight onto the wire with nothing to catch it.
    static func applyPlaintext(_ plaintext: [String: String], to request: inout URLRequest) {
        for (name, value) in plaintext {
            let lowercased = name.lowercased()
            guard !reserved.contains(lowercased),
                  !connectionScoped.contains(lowercased) else { continue }
            request.setValue(value, forHTTPHeaderField: name)
        }
    }
}
