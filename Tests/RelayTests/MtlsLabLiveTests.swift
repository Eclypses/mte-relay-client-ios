import os
import XCTest
@testable import Relay
@testable import RelayWire

/// Control plane client certificate rows against the shared lab (work item 17367).
///
/// Skipped unless `MTE_MTLS_LAB` names the lab folder (`.reports/tls-native-lab`, the one holding
/// `tls/`), so CI skips them. An SPM scheme passes no shell environment to the test process, but
/// xcodebuild passes each `TEST_RUNNER_` variable without its prefix, as in the command below; in
/// Xcode set it in the scheme's Test action (Edit Scheme, Arguments). The lab runs on the Mac per
/// its README fix 5, with `127.0.0.1 relay.mte.test` in `/etc/hosts`.
///
/// R4, R4b and R4c revoke or expire an identity. Start the lab's driver first so it acts on the
/// `MTLS_LAB_STEP` markers this suite logs:
///
///     xcrun simctl spawn booted log stream --level info \
///       --predicate 'eventMessage CONTAINS "MTLS_LAB_STEP"' | bash rows.sh
///     TEST_RUNNER_MTE_MTLS_LAB=<lab> xcodebuild test -scheme Relay \
///       -destination 'platform=iOS Simulator,name=<device>' \
///       -only-testing:RelayTests/MtlsLabLiveTests
///
/// The data path rows (A1, A3, R5, R6) need a keychain and run in `conformance/`.
final class MtlsLabLiveTests: XCTestCase {

    private static let password = "mte-lab"
    private static let siteA = "https://localhost:8443"
    private static let siteB = "https://relay.mte.test:8444"
    private static let markers = Logger(subsystem: "com.eclypses.relay.tests", category: "MtlsLab")

    private var tls: URL!

    override func setUpWithError() throws {
        guard let lab = ProcessInfo.processInfo.environment["MTE_MTLS_LAB"], !lab.isEmpty else {
            throw XCTSkip("MTE_MTLS_LAB is not set; the lab rows run on a Mac with the lab up")
        }
        tls = URL(fileURLWithPath: lab).appendingPathComponent("tls")
    }

    // MARK: Helpers

    private func identity(_ name: String) throws -> RelayClientIdentity {
        let file = tls.appendingPathComponent("\(name)-3des.p12")
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw XCTSkip("\(file.path) is missing")
        }
        return try RelayClientIdentity.pkcs12(try Data(contentsOf: file), password: Self.password)
    }

    private var labCA: SecCertificate {
        get throws {
            let der = try Data(contentsOf: tls.appendingPathComponent("ca.der"))
            return try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        }
    }

    private func client(_ identity: RelayClientIdentity?, trustLab: Bool = true) throws -> URLSessionRelayHTTPClient {
        URLSessionRelayHTTPClient(tls: RelayTLSOptions(clientIdentity: identity,
                                                       trustedCertificates: trustLab ? [try labCA] : nil))
    }

    private func discover(_ site: String, _ relayClient: URLSessionRelayHTTPClient) async throws -> RelayAuthResult {
        try await PairingHelper.verifyRelayServer(hostUrl: site, currentClientId: "", httpClient: relayClient)
    }

    private func step(_ name: String) {
        Self.markers.info("MTLS_LAB_STEP \(name, privacy: .public)")
        print("MTLS_LAB_STEP \(name)")
    }

    /// One discovery on the library's handler, recording whether the server asked for a
    /// certificate and the raw error, as round 3 asks of R4 on iOS.
    private func recordedDiscovery(_ site: String, _ relayClient: URLSessionRelayHTTPClient,
                                   _ row: String) async throws -> Error? {
        let handler = try XCTUnwrap(try relayClient.makeChallengeHandler())
        let recorder = ChallengeRecorder(handler: handler)
        let session = URLSession(configuration: URLSessionRelayHTTPClient.relayDefault(),
                                 delegate: recorder,
                                 delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let url = URL(string: Discovery.authUrl(base: site))!
        let (raw, classified): (Error?, Error?) = await withCheckedContinuation { continuation in
            let task = session.dataTask(with: url) { _, response, error in
                continuation.resume(returning: (error, error.map {
                    handler.classify($0, taskIdentifier: recorder.taskIdentifier, responded: response != nil)
                }))
            }
            recorder.taskIdentifier = task.taskIdentifier
            task.resume()
        }
        MTLSFixtures.report(self, "\(row): challenge seen \(recorder.challenged), \(MTLSFixtures.describe(raw))")
        return classified
    }

    private func assertRefused(_ error: Error?, _ reason: String, _ row: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case .clientCertificateRefused(let got, _)? = error as? RelayClientError else {
            return XCTFail("\(row): expected clientCertificateRefused(\(reason)), got \(String(describing: error))",
                           file: file, line: line)
        }
        XCTAssertEqual(got, reason, row, file: file, line: line)
    }

    // MARK: Rows

    /// R1: MRS A requires a certificate; none is set.
    func testR1NoIdentityIsHandshakeRefusedAtDiscovery() async throws {
        let relayClient = try client(nil)
        assertRefused(try await recordedDiscovery(Self.siteA, relayClient, "R1"), "handshake_refused", "R1 raw")
        do {
            _ = try await discover(Self.siteA, relayClient)
            XCTFail("R1: discovery succeeded without a certificate")
        } catch {
            assertRefused(error, "handshake_refused", "R1")
        }
    }

    /// R2: MRS B requires one for the dotted name; the relay answers 484.
    func testR2NoIdentityOnARequiredHostIs484ClientCertRequired() async throws {
        do {
            _ = try await discover(Self.siteB, try client(nil))
            XCTFail("R2: discovery succeeded")
        } catch {
            assertRefused(error, "client_cert_required", "R2")
        }
    }

    /// R3: `second` is outside B's allowed list.
    func testR3ADisallowedIdentityIs484ClientCertForbidden() async throws {
        do {
            _ = try await discover(Self.siteB, try client(try identity("second")))
            XCTFail("R3: discovery succeeded")
        } catch {
            assertRefused(error, "client_cert_forbidden", "R3")
        }
    }

    /// T1: the lab CA as the only anchor connects; the system's trust does not know it.
    func testT1TrustedCertificatesAndTheSystemTrust() async throws {
        let auth = try await discover(Self.siteA, try client(try identity("client")))
        XCTAssertFalse(auth.token.text.isEmpty)
        do {
            _ = try await discover(Self.siteA, try client(try identity("client"), trustLab: false))
            XCTFail("T1: the system trusted the lab CA")
        } catch {
            guard case .serverCertificateUntrusted? = error as? RelayClientError else {
                return XCTFail("T1: expected serverCertificateUntrusted, got \(error)")
            }
        }
    }

    /// U1: an absent keychain label fails before any connection.
    func testU1AnAbsentKeychainIdentityIsUnavailable() async throws {
        let label = "mtls-lab-absent-\(UUID().uuidString)"
        do {
            _ = try await discover(Self.siteA, try client(.keychain(label: label)))
            XCTFail("U1: discovery succeeded")
        } catch {
            guard case .clientIdentityUnavailable(let message)? = error as? RelayClientError else {
                return XCTFail("U1: expected clientIdentityUnavailable, got \(error)")
            }
            XCTAssertTrue(message.contains(label), message)
        }
    }

    /// R4 and R4c: `revocable` works, is revoked by the driver, and the next call is
    /// `handshake_refused`; a rotation to `client` then works within two calls.
    func testR4RevocationThenR4cRotationAwayFromIt() async throws {
        let relayClient = try client(try identity("revocable"))
        _ = try await discover(Self.siteA, relayClient)
        step("REVOKE")
        defer {
            step("RESET")
            step("END")
        }
        var refusal: Error?
        for attempt in 1...30 {
            let outcome = try await recordedDiscovery(Self.siteA, relayClient, "R4 attempt \(attempt)")
            if outcome != nil {
                refusal = outcome
                break
            }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
        assertRefused(refusal, "handshake_refused", "R4")

        let accepted = try identity("client")
        XCTAssertTrue(relayClient.tls?.setIdentity(accepted) ?? false)
        var rotated = false
        for attempt in 1...2 where !rotated {
            do {
                _ = try await discover(Self.siteA, relayClient)
                rotated = true
            } catch {
                MTLSFixtures.report(self, "R4c attempt \(attempt): \(MTLSFixtures.describe(error))")
            }
        }
        XCTAssertTrue(rotated, "R4c: the rotated identity was not presented within two calls")
    }

    /// R4s: R4 with system trust, no `trustedCertificates`. The revoked identity is refused with
    /// TLS alert 42, which URLSession reports as `-1202` like an untrusted server; it must still be
    /// `handshake_refused`. Needs the lab CA in the simulator's trust store
    /// (`xcrun simctl keychain booted add-root-cert <lab>/tls/ca.crt`) and
    /// `MTE_MTLS_LAB_SYSTEM_TRUST=1`, with the driver running as for R4. Remove the CA afterwards,
    /// or T1 fails: `simctl keychain reset` leaves it, so shut the simulator down and delete its
    /// row from `data/private/var/protected/trustd/private/TrustStore.sqlite3` (`tsettings`).
    func testR4sRevocationUnderSystemTrust() async throws {
        guard ProcessInfo.processInfo.environment["MTE_MTLS_LAB_SYSTEM_TRUST"] == "1" else {
            throw XCTSkip("R4s needs the lab CA in the simulator trust store and MTE_MTLS_LAB_SYSTEM_TRUST=1")
        }
        let relayClient = try client(try identity("revocable"), trustLab: false)
        _ = try await discover(Self.siteA, relayClient)
        step("REVOKE")
        defer {
            step("RESET")
            step("END")
        }
        var refusal: Error?
        for attempt in 1...30 {
            if let outcome = try await recordedDiscovery(Self.siteA, relayClient, "R4s attempt \(attempt)") {
                refusal = outcome
                break
            }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
        assertRefused(refusal, "handshake_refused", "R4s")
    }

    /// R4b: an identity from `short.sh short 3` works, then is refused once it expires.
    func testR4bAnExpiredIdentityIsHandshakeRefused() async throws {
        let relayClient = try client(try identity("short"))
        _ = try await discover(Self.siteA, relayClient)
        var refusal: Error?
        for attempt in 1...36 {
            try await Task.sleep(nanoseconds: 10_000_000_000)
            if let outcome = try await recordedDiscovery(Self.siteA, relayClient, "R4b attempt \(attempt)") {
                refusal = outcome
                break
            }
        }
        assertRefused(refusal, "handshake_refused", "R4b")
    }
}

/// Forwards challenges to the library's handler and notes whether a certificate was requested.
private final class ChallengeRecorder: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let handler: RelayTLSChallengeHandler
    var taskIdentifier = -1
    private(set) var challenged = false

    init(handler: RelayTLSChallengeHandler) {
        self.handler = handler
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate {
            challenged = true
        }
        handler.handle(challenge, taskIdentifier: task.taskIdentifier, completionHandler: completionHandler)
    }
}
