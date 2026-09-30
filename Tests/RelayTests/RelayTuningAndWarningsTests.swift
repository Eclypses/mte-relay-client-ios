import XCTest
@testable import Relay
@testable import RelayWire

/// Discovery's advisory half: values adopted from the relay, and warnings for configurations
/// that will not do what the caller appears to expect. None of it fails a request — which is
/// exactly why it needs pinning, since nothing else would notice if it stopped working.
final class RelayTuningAndWarningsTests: XCTestCase {

    // MARK: keep-alive derivation

    /// The derivation the host applies: a third of the relay's timeout, clamped to the range
    /// `RelayHostSettings` accepts. Mirrored here so the arithmetic is checkable without
    /// standing up a host, which needs the keychain.
    private func derivedInterval(fromTimeout seconds: Int) -> TimeInterval {
        let third = TimeInterval(seconds) / 3
        return min(max(third, 60), 600)
    }

    func testTheDevRelaysTimeoutGivesTheClampedMaximum() {
        // 7200s is what the dev relay reports. A third is 2400, above the 600 ceiling.
        XCTAssertEqual(derivedInterval(fromTimeout: 7200), 600)
    }

    func testAShortTimeoutGivesAProportionallyShortInterval() {
        // 360 / 3 = 120, inside the allowed range, so used as-is.
        XCTAssertEqual(derivedInterval(fromTimeout: 360), 120)
    }

    func testAVeryShortTimeoutIsClampedToTheMinimum() {
        // The client cannot poll faster than its own floor, which is what the warning about a
        // too-short relay timeout exists to say.
        XCTAssertEqual(derivedInterval(fromTimeout: 90), 60)
    }

    func testTheDefaultIntervalIsWithinTheAllowedRange() {
        let settings = RelayHostSettings()
        XCTAssertGreaterThanOrEqual(settings.keepAliveInterval, 60)
        XCTAssertLessThanOrEqual(settings.keepAliveInterval, 600)
    }

    // MARK: caller-configured settings

    func testAStoreDistinguishesConfiguredHostsFromDefaultedOnes() async {
        // The distinction the derivation depends on. It works only because the store does not
        // insert defaults on read — if it did, every host would look configured after one read.
        let store = RelayHostSettingsStore()

        let configured = await store.isConfiguredByCaller(for: "https://relay.example")
        XCTAssertFalse(configured)

        _ = await store.settings(for: "https://relay.example")
        let afterRead = await store.isConfiguredByCaller(for: "https://relay.example")
        XCTAssertFalse(afterRead, "reading settings must not count as configuring them")

        await store.updateSettings(RelayHostSettings(), for: "https://relay.example")
        let afterWrite = await store.isConfiguredByCaller(for: "https://relay.example")
        XCTAssertTrue(afterWrite)
    }

    // MARK: the relay's own headers

    func testTheForwardingSignalNeverReachesTheCaller() {
        // x-mte-plain-forwarded is the relay reporting what it merged from the hop. It is not
        // something the origin sent, and a caller receiving it would have no use for it.
        let decoded = [
            "x-mte-plain-forwarded": "cookie",
            "Content-Type": "application/json",
        ]

        let visible = RelayHeaderPolicy.strippingRelayOnlyHeaders(decoded)

        XCTAssertNil(visible["x-mte-plain-forwarded"])
        XCTAssertEqual(visible["Content-Type"], "application/json")
    }

    func testBothRelayOnlyHeadersAreStrippedTogether() {
        let visible = RelayHeaderPolicy.strippingRelayOnlyHeaders([
            "Set-Cookie": "a=1",
            "X-MTE-Plain-Forwarded": "cookie",
            "X-Keep": "yes",
        ])

        XCTAssertEqual(visible, ["X-Keep": "yes"],
                       "only headers the origin actually sent should survive")
    }

    // MARK: warning conditions


    /// Builds a discovery document with `extra` members merged in. Parsing itself is
    /// covered by `RelayWireTests` against the spec vectors; this is just a fixture.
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

    func testAHeaderTheRelayWillNotForwardIsIdentified() throws {
        // The premise of the warning: named in unencryptedHeaders, not in the relay's list.
        let discovery = try discovery(["forwardPlainHeaders": #"["x-trace-id"]"#])

        XCTAssertEqual(discovery.forwardsPlainHeader("x-tenant-id"), false,
                       "exposed on the hop and dropped — worth warning about")
        XCTAssertEqual(discovery.forwardsPlainHeader("x-trace-id"), true,
                       "allowed, so nothing to warn about")
    }

    func testARelayStatingNoListProducesNoWarning() throws {
        // nil rather than false: saying nothing about forwarding is not a promise that nothing
        // is forwarded, and warning on it would be guessing at an older relay.
        XCTAssertNil(try discovery().forwardsPlainHeader("x-anything"))
    }

    func testCookiesForwardedByTheRelayIsTheConditionWorthWarningAbout() throws {
        // Only worth saying when the relay would have forwarded them; against a relay that
        // does not, disabling cookies costs the caller nothing at the origin.
        XCTAssertEqual(true, try discovery(["forwardBrowserCookies": "true"]).boolMember("forwardBrowserCookies"))
        XCTAssertNil(try discovery().boolMember("forwardBrowserCookies"))
    }

    func testWarningsCanBeSilenced() {
        let original = RelayWarnings.enabled
        defer { RelayWarnings.enabled = original }

        XCTAssertTrue(original, "warnings are on by default: the conditions are silent otherwise")
        RelayWarnings.enabled = false
        XCTAssertFalse(RelayWarnings.enabled)
    }
}
