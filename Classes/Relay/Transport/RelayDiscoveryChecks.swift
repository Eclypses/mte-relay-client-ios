import Foundation
import RelayWire

/// A relay this client cannot talk to. Reported at setup, before any pairing work.
struct RelayIncompatibleError: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

/// Something worth telling the caller once, that does not stop the session.
struct RelayDiscoveryWarning {
    let key: String
    let message: String
}

/// The compatibility checks that run between auth and pairing.
///
/// All of them are cheap string and integer comparisons, and all of them catch a condition
/// whose only other symptom is a decode failure on the first frame -- by which point the
/// cause is several layers away from the error. The order mirrors
/// `mte-relay-browser/src/mte-relay/discovery.ts` and the Android `RelayDiscoveryChecks`,
/// because three implementations reporting the same misconfiguration differently is the
/// thing this refactor exists to end.
enum RelayDiscoveryChecks {

    static func assertCompatible(
        origin: String,
        discovery: Discovery,
        clientProfile: MteProfile,
        clientKyberStrength: Int
    ) throws -> [RelayDiscoveryWarning] {
        var warnings = [RelayDiscoveryWarning]()

        // 1. Frame version. The client picks the highest version both speak and writes it
        //    in every frame for the life of the session.
        guard discovery.selectFrameVersion() != nil else {
            throw RelayIncompatibleError("""
                \(origin) does not speak frame version \(Metadata.frameVersion). It \
                advertises \(discovery.frameVersions); this client speaks \
                [\(Metadata.frameVersion)]. Upgrade the relay.
                """)
        }
        if discovery.deprecatedFrameVersions.contains(Metadata.frameVersion) {
            warnings.append(.init(
                key: "frame-version-deprecated",
                message: "\(origin) lists frame version \(Metadata.frameVersion) as deprecated. Plan a client upgrade."
            ))
        }

        // 2. The MTE profile settings, and only the settings.
        //
        //    The probe differs between a client build and a server build by design, so a
        //    whole-string comparison fails every correct deployment -- while reporting
        //    "profile mismatch", which sends the reader to the one place that is fine.
        //    Measured live on Android: the settings matched byte for byte on the first
        //    run while the probes differed.
        if !discovery.mteProfile.isEmpty {
            let comparison = clientProfile.compared(toServer: MteProfile(discovery.mteProfile))
            guard comparison.compatible else {
                throw RelayIncompatibleError("""
                    MTE profile mismatch with \(origin) on \(comparison.mismatched.joined(separator: ", ")). \
                    The relay reports "\(discovery.mteProfile)" and this client is \
                    "\(clientProfile.text)"; the two library builds cannot interoperate.
                    """)
            }
            if comparison.probeDiffers {
                warnings.append(.init(
                    key: "mte-profile-probe",
                    message: """
                        The relay's MTE probe is \(comparison.serverProbe) and this client's is \
                        \(comparison.clientProbe). Every settings field agrees, so pairing \
                        proceeds: a mobile client links the MTE client build and the relay links \
                        the server build, and the two produce different probe bytes by design.
                        """
                ))
            }
        }

        // 3. Kyber strength. A mismatch yields a secret neither side can decrypt, and
        //    nothing in that failure names Kyber.
        guard discovery.kyberStrength == clientKyberStrength else {
            throw RelayIncompatibleError("""
                Kyber strength mismatch with \(origin): the relay reports \
                \(discovery.kyberStrength) and this client uses \(clientKyberStrength).
                """)
        }

        // 4. The encode type has to be one the relay carries metadata bounds for; a type
        //    it does not bound is a type it does not accept. The caller checks that,
        //    because only it knows which type this session uses.
        //
        //    A failed *client* probe is deliberately not checked here. Discovery is a
        //    comparison of two descriptions; a library that never loaded is a local fault,
        //    and it is caught where the profile is actually sent -- at pairing -- so a
        //    caller who never pairs is not stopped by it.
        return warnings
    }

    /// Whether the relay bounds metadata for `type`, which is how it says it accepts it.
    static func accepts(_ discovery: Discovery, _ type: MteType) -> Bool {
        discovery.maxMetadataBytes[type] != nil
    }
}

// MARK: - Deployment policy carried in the same document

/// The members that are relay *deployment* policy rather than protocol, so they stay in
/// the raw document rather than widening the shared type SocketX also consumes.
extension Discovery {

    private func stringList(_ name: String) -> [String]? {
        raw[name]?.arrayValue?.compactMap(\.stringValue)
    }

    func intMember(_ name: String) -> Int? {
        raw[name]?.numberText.flatMap(Int.init)
    }

    func boolMember(_ name: String) -> Bool? {
        raw[name]?.boolValue
    }

    /// Whether `routeOrPath` names a route the relay forwards upstream without MTE framing.
    ///
    /// Pass-through removes the encryption, not the proxying: the origin still has to
    /// serve the route. Listing one the origin does not implement gets an unencrypted 404
    /// rather than a working endpoint.
    ///
    /// Matching follows the server's own rule: an exact match, or a prefix match when the
    /// entry ends in a star, comparing against the entry with the star removed. Any query
    /// string is dropped first, because the relay's routes are paths and callers hand
    /// routes around with the query attached.
    func isPassThrough(_ routeOrPath: String) -> Bool {
        guard let routes = stringList("passThroughRoutes") else { return false }
        var path = routeOrPath.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]
        if !path.hasPrefix("/") { path = "/" + path }
        return routes.contains { entry in
            if entry.isEmpty { return false }
            if entry.hasSuffix("*") { return path.hasPrefix(entry.dropLast()) }
            return path == entry
        }
    }

    /// Whether the relay will forward a header sent in the clear on to the origin.
    ///
    /// Returns nil when the domain states no list at all, which is not the same as an
    /// empty one: a relay saying nothing about forwarding is not a promise that nothing is
    /// forwarded, and warning on it would be guessing.
    func forwardsPlainHeader(_ name: String) -> Bool? {
        guard let list = stringList("forwardPlainHeaders")?.map({ $0.lowercased() }) else { return nil }
        let lowered = name.lowercased()
        if Discovery.neverForwarded.contains(lowered) || lowered.hasPrefix("content-") {
            return false
        }
        return list.contains { entry in
            if entry == "*" { return true }
            guard entry.contains("*") else { return entry == lowered }
            // The server's glob rule: split on stars, escape the literal pieces, join with
            // "match anything", anchor both ends.
            let pattern = "^" + entry.components(separatedBy: "*")
                .map { NSRegularExpression.escapedPattern(for: $0) }
                .joined(separator: ".*") + "$"
            return lowered.range(of: pattern, options: [.regularExpression]) != nil
        }
    }

    /// Names no `forwardPlainHeaders` entry can opt into the upstream request, including
    /// under the wildcard. The server excludes them outright, so a caller who sends one in
    /// the clear gets the exposure without the delivery and should be told.
    ///
    /// `Content-*` is handled by prefix rather than listed: they all describe the frame
    /// POST rather than the inner request, whose real ones are inside the frame.
    private static let neverForwarded: Set<String> = [
        "host",
        "accept-encoding", // a compressing origin would return bytes the client cannot decode
        "cookie",          // governed by forwardBrowserCookies, never by the allowlist
        "expect",          // 100-continue is per hop; forwarding it stalls the upstream send
        "x-mte-relay-route",
        "x-mte-relay-client",
        // RFC 7230 hop-by-hop
        "connection", "proxy-connection", "keep-alive", "proxy-authenticate",
        "proxy-authorization", "te", "trailer", "transfer-encoding", "upgrade",
    ]
}
