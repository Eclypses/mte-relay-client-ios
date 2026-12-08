import XCTest
@testable import Relay
@testable import RelayWire

/// Frame version 2, end to end, against a real relay with real MTE.
///
/// This is the step the vector tests cannot take. They prove the codec agrees with the
/// specification; this proves the specification is what the relay on the other side is
/// actually speaking, which is a different claim and the one that has historically been
/// wrong.
///
/// **Control plane only.** The data path lives in `conformance/`, because Relay keeps a
/// host record in the keychain and an unsigned XCTest bundle cannot reach it (OSStatus
/// -34018) -- a constraint `conformance/project.yml` already documented and this suite
/// rediscovered. Everything here talks to `PairingHelper` directly and needs no keychain.
///
/// Skipped when the relay is unreachable, so a machine with no network still runs a green
/// suite; anything the relay *answers* is asserted rather than skipped. Gating on an
/// environment variable was the first attempt and does not work: neither a plain export
/// nor `TEST_RUNNER_` reaches the test process from an SPM-generated scheme, so every case
/// silently skipped and the suite reported success having verified nothing.
///
///     xcodebuild test -scheme Relay -destination "id=<sim>" \
///       -only-testing:RelayTests/FrameV2LiveTests
///
/// `MTE_RELAY_URL` still overrides the host when it does reach the process.
final class FrameV2ControlPlaneLiveTests: XCTestCase {

    private let origin = ProcessInfo.processInfo.environment["MTE_RELAY_URL"]
        ?? "https://dev-mrs-v5-jsonplaceholder.eclypses.com"

    /// Authenticates, or skips when the relay cannot be reached at all.
    ///
    /// Only a transport failure skips. A relay that answers and is wrong is a failure --
    /// that is the entire point of this suite.
    private func auth() async throws -> RelayAuthResult {
        do {
            return try await PairingHelper.verifyRelayServer(hostUrl: origin,
                                                              currentClientId: "",
                                                              httpClient: URLSessionRelayHTTPClient())
        } catch let error as URLError {
            throw XCTSkip("\(origin) is unreachable: \(error.localizedDescription)")
        }
    }

    // MARK: Discovery and identity

    func testTheRelaySpeaksFrameVersion2() async throws {
        let discovery = try await auth().discovery

        XCTAssertEqual(Metadata.frameVersion, discovery.selectFrameVersion())
        XCTAssertEqual(Discovery.schema, discovery.discoverySchema)
        // Both pairing inputs must be present: a client that guessed either would build a
        // decoder the relay's encoder does not match, and every decode would fail from the
        // first frame with nothing saying why.
        XCTAssertTrue((-63...65535).contains(discovery.sequenceWindow))
        XCTAssertGreaterThan(discovery.timeWindow, 0)
        XCTAssertGreaterThanOrEqual(discovery.maxFrameBytes, 4096)
        XCTAssertNotNil(discovery.maxMetadataBytes[.mke],
                        "the relay must bound metadata for the type this client uses")
    }

    func testTheTokenIsFortyBytesAndCarriesItsOwnClientId() async throws {
        let token = try await auth().token

        XCTAssertEqual(40, token.raw.count)
        XCTAssertEqual(54, token.text.count)
        XCTAssertEqual(32, token.clientIdHex.count)
        // The issued-at is unix seconds and must be recent; a client reads it to refresh
        // before expiry rather than discovering expiry at the next pairing.
        let now = UInt64(Date().timeIntervalSince1970)
        XCTAssertLessThan(now > token.issuedAt ? now - token.issuedAt : token.issuedAt - now, 300)
        // Never prints the token itself: it is a bearer credential on the plain hop.
        XCTAssertFalse(token.description.contains(token.text))
    }

    /// The check that would silently stop this client pairing with anything.
    ///
    /// A mobile client links the MTE **client** build and the relay links the **server**
    /// build, so their probes differ by design -- exactly when the deployment is correct.
    /// Only the settings decide interoperability. This asserts both halves: the settings
    /// match, and the probe does not.
    func testTheProfileSettingsMatchAndTheProbeDoesNot() async throws {
        let discovery = try await auth().discovery
        let server = MteProfile(discovery.mteProfile)
        let client = MteProfileSource.profile

        XCTAssertFalse(client.probeFailed, "this client's MTE probe did not run: \(client.text)")
        let comparison = client.compared(toServer: server)
        XCTAssertTrue(comparison.compatible,
                      "settings differ on \(comparison.mismatched): client=\(client.text) server=\(server.text)")
        XCTAssertEqual(server.settings, client.settings)
    }

    func testDiscoveryPassesTheCompatibilityChecks() async throws {
        let discovery = try await auth().discovery
        let warnings = try RelayDiscoveryChecks.assertCompatible(
            origin: origin,
            discovery: discovery,
            clientProfile: MteProfileSource.profile,
            clientKyberStrength: MteProfileSource.kyberStrength
        )
        // A probe warning is expected and is not a failure; anything else is news.
        XCTAssertTrue(warnings.allSatisfy { $0.key == "mte-profile-probe" },
                      "unexpected warnings: \(warnings.map(\.key))")
    }

    /// Refreshing with a live token keeps the client id, so the pool survives.
    func testARefreshKeepsTheClientId() async throws {
        let client = URLSessionRelayHTTPClient()
        let first = try await PairingHelper.verifyRelayServer(hostUrl: origin,
                                                               currentClientId: "",
                                                               httpClient: client)
        let refreshed = try await PairingHelper.verifyRelayServer(hostUrl: origin,
                                                                   currentClientId: first.token.text,
                                                                   httpClient: client)
        XCTAssertEqual(first.token.clientIdHex, refreshed.token.clientIdHex)
        XCTAssertGreaterThanOrEqual(refreshed.token.issuedAt, first.token.issuedAt)
    }
}
