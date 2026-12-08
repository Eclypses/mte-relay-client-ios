import XCTest
@testable import Relay
@testable import RelayWire

/// Discovery as this library *uses* it.
///
/// Parsing itself is covered by `RelayWireTests` against the spec vectors, which are
/// normative; this covers the two things that live in the Relay target instead: the
/// compatibility checks that run between auth and pairing, and the deployment policy the
/// relay carries in the same document.
final class RelayDiscoveryTests: XCTestCase {

    /// Builds a discovery document with `overrides` replacing the defaults.
    ///
    /// Replacing, not appending: the parser refuses duplicate keys at any level, which is
    /// correct -- two values for one member is how a document means two things -- so a
    /// helper that appended would fail every case that changes a default.
    private func discovery(_ overrides: [String: String] = [:]) throws -> Discovery {
        var members: [String: String] = [
            "discoverySchema": "1",
            "buildVersion": "\"5.0.0\"",
            "frameVersions": "[2]",
            "features": "[]",
            "mteProfile": "\"\"",
            "kyberStrength": "1024",
            "sequenceWindow": "-63",
            "timeWindow": "1000",
            "maxFrameBytes": "65536",
            "maxMessageBytes": "1048576",
            "maxMetadataBytes": "{\"MKE\":61439,\"MTE\":61439}",
            "transports": "[\"http\"]",
        ]
        overrides.forEach { members[$0.key] = $0.value }
        let body = members.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ",")
        return try Discovery.parse("{\(body)}")
    }

    private let clientProfile = MteProfile.build(
        version: "4.2.1", tokBytes: 8, drbg: "CTR-AES256-DF", cipher: "AES-256-CTR",
        hash: "SHA-256", verifiers: "CRC32", kyberStrength: 1024, probe: "cccccccccccccccc"
    )

    // MARK: Compatibility

    func testACompatibleRelayPassesWithNoWarnings() throws {
        let warnings = try RelayDiscoveryChecks.assertCompatible(
            origin: "https://relay.example",
            discovery: try discovery(),
            clientProfile: clientProfile,
            clientKyberStrength: 1024
        )
        XCTAssertTrue(warnings.isEmpty, "\(warnings.map(\.key))")
    }

    func testARelayThatDoesNotSpeakFrameVersion2IsRefused() throws {
        let older = try Discovery.parse("""
            {"discoverySchema":1,"buildVersion":"5.0.0","frameVersions":[1],"features":[],
             "mteProfile":"","kyberStrength":1024,"maxFrameBytes":65536,
             "maxMessageBytes":1048576,"maxMetadataBytes":{"MKE":1},"transports":["http"]}
            """)
        XCTAssertThrowsError(try RelayDiscoveryChecks.assertCompatible(
            origin: "https://relay.example",
            discovery: older,
            clientProfile: clientProfile,
            clientKyberStrength: 1024
        )) { error in
            XCTAssertTrue("\(error)".contains("frame version"), "\(error)")
        }
    }

    /// The check that would silently stop this client pairing with anything.
    ///
    /// A mobile client links the MTE *client* build and the relay the *server* build, so
    /// their probes differ by design -- exactly when the deployment is correct. Only the
    /// settings decide interoperability. Measured live on Android: the settings matched
    /// byte for byte on the first run while the probes differed.
    func testADifferingProbeAloneIsAWarningAndNotAFailure() throws {
        let serverProfile = MteProfile.build(
            version: "4.2.1", tokBytes: 8, drbg: "CTR-AES256-DF", cipher: "AES-256-CTR",
            hash: "SHA-256", verifiers: "CRC32", kyberStrength: 1024, probe: "ssssssssssssssss"
        )
        let warnings = try RelayDiscoveryChecks.assertCompatible(
            origin: "https://relay.example",
            discovery: try discovery(["mteProfile": "\"\(serverProfile.text)\""]),
            clientProfile: clientProfile,
            clientKyberStrength: 1024
        )
        XCTAssertEqual(["mte-profile-probe"], warnings.map(\.key))
    }

    func testADifferingSettingsFieldIsAFailure() throws {
        let serverProfile = MteProfile.build(
            version: "4.2.1", tokBytes: 8, drbg: "CTR-AES256-DF", cipher: "AES-128-CTR",
            hash: "SHA-256", verifiers: "CRC32", kyberStrength: 1024, probe: "cccccccccccccccc"
        )
        XCTAssertThrowsError(try RelayDiscoveryChecks.assertCompatible(
            origin: "https://relay.example",
            discovery: try discovery(["mteProfile": "\"\(serverProfile.text)\""]),
            clientProfile: clientProfile,
            clientKyberStrength: 1024
        )) { error in
            XCTAssertTrue("\(error)".contains("cipher"), "\(error)")
        }
    }

    func testAKyberMismatchFailsNamingBothStrengths() throws {
        XCTAssertThrowsError(try RelayDiscoveryChecks.assertCompatible(
            origin: "https://relay.example",
            discovery: try discovery(["kyberStrength": "768"]),
            clientProfile: clientProfile,
            clientKyberStrength: 1024
        )) { error in
            XCTAssertTrue("\(error)".contains("768") && "\(error)".contains("1024"), "\(error)")
        }
    }

    /// A type the relay does not bound metadata for is a type it does not accept.
    func testTheEncodeTypeMustBeBounded() throws {
        let mteOnly = try Discovery.parse("""
            {"discoverySchema":1,"buildVersion":"5.0.0","frameVersions":[2],"features":[],
             "mteProfile":"","kyberStrength":1024,"maxFrameBytes":65536,
             "maxMessageBytes":1048576,"maxMetadataBytes":{"MTE":61439},"transports":["http"]}
            """)
        XCTAssertFalse(RelayDiscoveryChecks.accepts(mteOnly, .mke))
        XCTAssertTrue(RelayDiscoveryChecks.accepts(mteOnly, .mte))
        XCTAssertTrue(RelayDiscoveryChecks.accepts(try discovery(), .mke))
    }

    /// The live dev relay's own response, so a document this client will actually meet is
    /// known to parse and to be compatible.
    func testTheLiveDevRelaysActualResponseParses() throws {
        let live = try Discovery.parse("""
            {"discoverySchema":1,"buildVersion":"5.0.0-beta.4","frameVersions":[2],
             "features":["http","keepalive","plain-headers","browser-cookies","pass-through","relay-error-header"],
             "mteProfile":"mte/4.2.1;tok=8;drbg=mte_drbgs_ctr_aes256_df;cipher=mte_ciphers_aes256_ctr;hash=mte_hashes_sha256;verifiers=mte_verifiers_seq;kyber=1024;probe=a8fb6e960df209ea",
             "configVersion":12,"kyberStrength":1024,"sequenceWindow":-63,"timeWindow":1000,
             "maxFrameBytes":65536,"maxMessageBytes":65536,
             "maxMetadataBytes":{"MKE":61439,"MTE":7168},"maxPairsPerBatch":100,
             "maxPairsPerClient":200,"maxPairBytes":1073741824,"maxPairSeconds":86400,
             "maxRequestSeconds":30,"maxResponseSeconds":0,"idleTimeoutSeconds":90,
             "pingIntervalSeconds":25,"drainSeconds":30,"sessionTimeoutSeconds":7200,
             "tokenMaxAgeSeconds":86400,"transports":["http"],"stateMode":"shared",
             "routeHeader":"X-MTE-Relay-Route","maxRequestBodyBytes":3145728,
             "passThroughRoutes":["/healthz"],"forwardPlainHeaders":["x-trace-id"],
             "forwardBrowserCookies":true}
            """)
        XCTAssertEqual(2, live.selectFrameVersion())
        XCTAssertEqual(-63, live.sequenceWindow)
        XCTAssertEqual(1000, live.timeWindow)
        XCTAssertEqual(3_145_728, live.maxRequestBodyBytes)
        XCTAssertTrue(live.isPassThrough("/healthz"))
        XCTAssertEqual(true, live.forwardsPlainHeader("x-trace-id"))
        XCTAssertEqual(true, live.boolMember("forwardBrowserCookies"))
        XCTAssertEqual(7200, live.intMember("sessionTimeoutSeconds"))
    }

    // MARK: Pass-through routes

    func testAnExactRouteMatches() throws {
        let d = try discovery(["passThroughRoutes": #"["/healthz"]"#])
        XCTAssertTrue(d.isPassThrough("/healthz"))
        XCTAssertFalse(d.isPassThrough("/healthzz"))
    }

    /// An entry of `/public/` plus a star matches `/public/x` and not `/publicx` -- the
    /// prefix keeps its trailing slash.
    func testATrailingStarMatchesOnThePrefixIncludingItsSlash() throws {
        let d = try discovery(["passThroughRoutes": #"["/public/*"]"#])
        XCTAssertTrue(d.isPassThrough("/public/thing"))
        XCTAssertFalse(d.isPassThrough("/publicthing"))
    }

    /// The relay's routes are paths, and callers hand routes around with the query attached.
    func testTheQueryStringIsIgnoredWhenMatching() throws {
        let d = try discovery(["passThroughRoutes": #"["/healthz"]"#])
        XCTAssertTrue(d.isPassThrough("/healthz?verbose=1"))
    }

    func testARelayListingNoRoutesFramesEverything() throws {
        XCTAssertFalse(try discovery().isPassThrough("/healthz"))
        XCTAssertFalse(try discovery().isPassThrough("/anything"))
    }

    // MARK: Plain header forwarding

    func testAListedHeaderIsReportedAsForwarded() throws {
        let d = try discovery(["forwardPlainHeaders": #"["x-trace-id"]"#])
        XCTAssertEqual(true, d.forwardsPlainHeader("X-Trace-Id"), "the comparison is case-insensitive")
        XCTAssertEqual(false, d.forwardsPlainHeader("x-other"))
    }

    func testAGlobEntryMatchesOnItsLiteralPieces() throws {
        let d = try discovery(["forwardPlainHeaders": #"["x-abc-*"]"#])
        XCTAssertEqual(true, d.forwardsPlainHeader("x-abc-trace"))
        XCTAssertEqual(false, d.forwardsPlainHeader("y-abc-trace"))
    }

    /// The wildcard forwards everything the server does not exclude outright. A caller who
    /// sends an excluded name in the clear gets the exposure without the delivery.
    func testTheWildcardForwardsEverythingNotHardExcluded() throws {
        let d = try discovery(["forwardPlainHeaders": #"["*"]"#])
        XCTAssertEqual(true, d.forwardsPlainHeader("x-anything"))
        for excluded in ["host", "cookie", "connection", "accept-encoding", "content-length"] {
            XCTAssertEqual(false, d.forwardsPlainHeader(excluded), excluded)
        }
    }

    /// Nil, not false: a relay saying nothing about forwarding is not a promise that
    /// nothing is forwarded, and warning on it would be guessing.
    func testARelayStatingNoListReportsNilRatherThanFalse() throws {
        XCTAssertNil(try discovery().forwardsPlainHeader("x-anything"))
    }
}
