import XCTest
@testable import Relay
@testable import RelayWire

/// The client identity and TLS option types, without a network (work item 17367).
final class ClientIdentityTests: XCTestCase {

    // MARK: PKCS#12 (P1)

    func testTheRecommendedExportLoadsWithItsLeafAndNoRoot() throws {
        let identity = try MTLSFixtures.identity("client")
        let resolved = try identity.resolve()

        XCTAssertEqual(resolved.key, RelayClientIdentity.sha256Hex(try MTLSFixtures.leaf("client")))
        XCTAssertEqual(identity.key, resolved.key)
        XCTAssertTrue(resolved.certificates.isEmpty, "the leaf and the self signed CA are not intermediates")
        XCTAssertEqual(identity.label, "client")
    }

    /// The OpenSSL 3 default (PBES2, AES-256-CBC, SHA-256 MAC) loads from iOS 18 on; earlier
    /// versions fail with the text that names the export to use. CI records which one it ran.
    func testTheOpenSSL3DefaultExportLoadsOrFailsWithTheExportAdvice() throws {
        let data = try MTLSFixtures.data("client-modern.p12")
        do {
            let identity = try RelayClientIdentity.pkcs12(data, password: MTLSFixtures.password)
            MTLSFixtures.report(self, "P1 client-modern.p12 (OpenSSL 3 default) loads")
            XCTAssertEqual(identity.key, RelayClientIdentity.sha256Hex(try MTLSFixtures.leaf("client")))
        } catch RelayClientError.invalidConfiguration(let message) {
            MTLSFixtures.report(self, "P1 client-modern.p12 (OpenSSL 3 default) fails: \(message)")
            if #available(iOS 18, *) {
                XCTFail("iOS 18 reads the OpenSSL 3 default PKCS#12: \(message)")
            }
            XCTAssertTrue(message.hasPrefix("Could not read the PKCS#12 data ("), message)
            XCTAssertTrue(message.contains("-certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1"), message)
        }
    }

    func testAWrongPasswordSaysSo() throws {
        let data = try MTLSFixtures.data("client.p12")
        XCTAssertThrowsError(try RelayClientIdentity.pkcs12(data, password: "not-the-password")) { error in
            guard case .invalidConfiguration(let message)? = error as? RelayClientError else {
                return XCTFail("expected invalidConfiguration, got \(error)")
            }
            XCTAssertEqual(message, PKCS12Text.wrongPassword)
        }
    }

    func testBytesThatAreNotPKCS12AreRefusedWithTheExportAdvice() {
        XCTAssertThrowsError(try RelayClientIdentity.pkcs12(Data("not a pkcs12 file".utf8), password: "x")) { error in
            guard case .invalidConfiguration(let message)? = error as? RelayClientError else {
                return XCTFail("expected invalidConfiguration, got \(error)")
            }
            XCTAssertTrue(message.hasPrefix("Could not read the PKCS#12 data (OSStatus "), message)
        }
    }

    // MARK: Equality

    func testIdentitiesCompareByLeafLabelOrReference() throws {
        let client = try MTLSFixtures.identity("client")
        XCTAssertEqual(client, try MTLSFixtures.identity("client"), "two imports of one file")
        XCTAssertNotEqual(client, try MTLSFixtures.identity("second"))
        XCTAssertEqual(RelayClientIdentity.keychain(label: "a"), .keychain(label: "a"))
        XCTAssertNotEqual(RelayClientIdentity.keychain(label: "a"), .keychain(label: "a", accessGroup: "g"))
        let secIdentity = try MTLSFixtures.secIdentity("client")
        XCTAssertEqual(RelayClientIdentity.identity(secIdentity), .identity(secIdentity))
        XCTAssertNotEqual(client, .identity(secIdentity), "different sources never compare equal")
        XCTAssertNil(RelayClientIdentity.keychain(label: "a").key, "unknown until read")
    }

    func testTrustedCertificatesCompareAsSetsAndNilEqualsEmpty() throws {
        let ca = try MTLSFixtures.ca
        let other = try MTLSFixtures.otherCA
        XCTAssertEqual(RelayTLSOptions(trustedCertificates: [ca, other]), RelayTLSOptions(trustedCertificates: [other, ca]))
        XCTAssertEqual(RelayTLSOptions(trustedCertificates: nil), RelayTLSOptions(trustedCertificates: []))
        XCTAssertNotEqual(RelayTLSOptions(trustedCertificates: [ca]), RelayTLSOptions(trustedCertificates: [other]))
        XCTAssertNil(RelayTLSOptions(trustedCertificates: []).anchors, "empty uses the system's trust")
    }

    // MARK: State and Relay

    func testTheStateIgnoresAnEqualIdentityAndReportsTheKey() throws {
        let client = try MTLSFixtures.identity("client")
        let state = RelayTLSState(options: RelayTLSOptions(clientIdentity: client))
        XCTAssertFalse(state.setIdentity(try MTLSFixtures.identity("client")), "equal identity is a no op")
        XCTAssertEqual(state.identityKey(), client.key)
        XCTAssertTrue(state.setIdentity(nil))
        XCTAssertNil(state.identityKey())
        XCTAssertFalse(try state.makeHandler().hasIdentity)
    }

    func testAnAbsentKeychainLabelIsUnavailableNamingTheLabel() {
        let state = RelayTLSState(options: RelayTLSOptions(clientIdentity: .keychain(label: "relay-tests-absent")))
        XCTAssertThrowsError(try state.makeHandler()) { error in
            guard case .clientIdentityUnavailable(let message)? = error as? RelayClientError else {
                return XCTFail("expected clientIdentityUnavailable, got \(error)")
            }
            XCTAssertTrue(message.hasPrefix("The client identity relay-tests-absent could not be loaded: "), message)
            XCTAssertTrue(message.hasSuffix("."), message)
        }
    }

    func testSetClientIdentityNeedsAClientBuiltWithTLSOptions() async throws {
        let relay = try await Relay(httpClient: NoopRelayHTTPClient())
        do {
            try await relay.setClientIdentity(nil)
            XCTFail("a relay without TLS options has no identity to change")
        } catch RelayClientError.invalidConfiguration(let message) {
            XCTAssertTrue(message.contains("URLSessionRelayHTTPClient(configuration:tls:)"), message)
        }

        let withTLS = try await Relay(httpClient: URLSessionRelayHTTPClient(tls: RelayTLSOptions()))
        try await withTLS.setClientIdentity(try MTLSFixtures.identity("client"))
    }

    // MARK: Errors

    func testTheNewKindsDescribeThemselvesAndOnlyTwoStop() {
        let refused = RelayClientError.clientCertificateRefused(reason: "client_cert_required", message: "client_cert_required: x")
        let unavailable = RelayClientError.clientIdentityUnavailable("The client identity a could not be loaded: b.")
        let untrusted = RelayClientError.serverCertificateUntrusted("untrusted")
        XCTAssertEqual(refused.errorDescription, "client_cert_required: x")
        XCTAssertEqual(unavailable.errorDescription, "The client identity a could not be loaded: b.")
        XCTAssertEqual(untrusted.errorDescription, "untrusted")
        XCTAssertTrue(refused.isStopKind && untrusted.isStopKind)
        XCTAssertFalse(unavailable.isStopKind, "a device unlock fixes it; the next call tries again")
        XCTAssertTrue(refused.isTLSKind && unavailable.isTLSKind && untrusted.isTLSKind)
        XCTAssertFalse(RelayClientError.networkFailure.isTLSKind)
    }

    func testOnly484CertificateReasonsBecomeRefusals() {
        for reason in [RelayClientError.clientCertRequired, RelayClientError.clientCertForbidden, RelayClientError.authzRevoked] {
            guard case .clientCertificateRefused(let got, let message)? =
                    RelayClientError.certificateRefusal(code: 484, reason: reason, serverMessage: nil) else {
                return XCTFail(reason)
            }
            XCTAssertEqual(got, reason)
            XCTAssertTrue(message.hasPrefix("\(reason): "), message)
        }
        XCTAssertNil(RelayClientError.certificateRefusal(code: 484, reason: "target_forbidden", serverMessage: nil))
        XCTAssertNil(RelayClientError.certificateRefusal(code: 475, reason: "client_cert_required", serverMessage: nil))
    }
}

/// `RelayTLSChallengeHandler.classify`: the `handshake_refused` conditions, with a fake clock.
final class TLSFailureClassifierTests: XCTestCase {

    private final class Clock: @unchecked Sendable {
        var now = ContinuousClock.now
    }

    private func makeHandler(_ clock: Clock, identity: Bool = true) throws -> RelayTLSChallengeHandler {
        RelayTLSChallengeHandler(identity: identity ? try MTLSFixtures.identity("client").resolve() : nil,
                                 anchors: nil,
                                 now: { clock.now })
    }

    private func urlError(_ code: Int) -> NSError {
        NSError(domain: NSURLErrorDomain, code: code)
    }

    private func reason(_ error: Error) -> String? {
        guard case .clientCertificateRefused(let reason, _)? = error as? RelayClientError else { return nil }
        return reason
    }

    func testAFailureSoonAfterTheCertificateRequestIsARefusal() throws {
        let clock = Clock()
        let handler = try makeHandler(clock)
        handler.recordCertificateRequest(taskIdentifier: 1)
        clock.now = clock.now.advanced(by: .seconds(1))

        let error = handler.classify(urlError(NSURLErrorNetworkConnectionLost), taskIdentifier: 1, responded: false)
        XCTAssertEqual(reason(error), "handshake_refused")
        XCTAssertTrue(error.localizedDescription.contains("It refused the identity this client presented"))
    }

    func testTheWindowIsTimedFromTheLatestRequest() throws {
        let clock = Clock()
        let handler = try makeHandler(clock)
        handler.recordCertificateRequest(taskIdentifier: 1)
        clock.now = clock.now.advanced(by: .seconds(30))
        handler.recordCertificateRequest(taskIdentifier: 1)
        clock.now = clock.now.advanced(by: .seconds(2))

        XCTAssertEqual(reason(handler.classify(urlError(-1005), taskIdentifier: 1, responded: false)), "handshake_refused")
    }

    func testAFailurePastTheWindowStaysANetworkError() throws {
        let clock = Clock()
        let handler = try makeHandler(clock)
        handler.recordCertificateRequest(taskIdentifier: 1)
        clock.now = clock.now.advanced(by: .seconds(11))

        let original = urlError(-1005)
        XCTAssertTrue(handler.classify(original, taskIdentifier: 1, responded: false) as NSError === original)
    }

    func testNoCertificateRequestMeansNoRefusal() throws {
        let handler = try makeHandler(Clock())
        XCTAssertNil(reason(handler.classify(urlError(-1005), taskIdentifier: 7, responded: false)))
    }

    func testAResponseATimeoutACancelAndPathErrorsAreNeverRefusals() throws {
        let clock = Clock()
        let handler = try makeHandler(clock)
        handler.recordCertificateRequest(taskIdentifier: 1)
        XCTAssertNil(reason(handler.classify(urlError(-1005), taskIdentifier: 1, responded: true)), "a response arrived")
        for code in [NSURLErrorTimedOut, NSURLErrorCancelled, -1009, -1018, -1020] {
            XCTAssertNil(reason(handler.classify(urlError(code), taskIdentifier: 1, responded: false)), "\(code)")
        }
    }

    /// -1205 and -1206 skip the request and window conditions only.
    func testRejectedAndRequiredCodesNeedNoRequestButStillNeedNoResponse() throws {
        let handler = try makeHandler(Clock(), identity: false)
        for code in [-1205, -1206] {
            let error = handler.classify(urlError(code), taskIdentifier: 9, responded: false)
            XCTAssertEqual(reason(error), "handshake_refused", "\(code)")
            XCTAssertTrue(error.localizedDescription.contains("No client identity is set"))
            XCTAssertNil(reason(handler.classify(urlError(code), taskIdentifier: 9, responded: true)),
                         "\(code) with a response, as a server's 403 gives it, is not a refusal")
        }
    }

    func testServerTrustCodesAreUntrusted() throws {
        let handler = try makeHandler(Clock())
        for code in [-1201, -1202, -1203, -1204] {
            guard case .serverCertificateUntrusted? = handler.classify(urlError(code), taskIdentifier: 1, responded: false)
                    as? RelayClientError else {
                return XCTFail("\(code)")
            }
        }
    }

    /// A server refusing the client's certificate sends TLS alert 42, which URLSession reports as
    /// `-1202`, the server trust code. Once this task's own evaluation passed the server's
    /// certificate, that code within the window is the refusal.
    func testAServerTrustCodeAfterTrustPassedIsARefusal() throws {
        let clock = Clock()
        let handler = try makeHandler(clock)
        handler.recordTrustPassed(taskIdentifier: 1)
        handler.recordCertificateRequest(taskIdentifier: 1)
        for code in [-1201, -1202, -1203, -1204] {
            XCTAssertEqual(reason(handler.classify(urlError(code), taskIdentifier: 1, responded: false)), "handshake_refused", "\(code)")
        }
        clock.now = clock.now.advanced(by: .seconds(11))
        guard case .serverCertificateUntrusted? = handler.classify(urlError(-1202), taskIdentifier: 1, responded: false)
                as? RelayClientError else {
            return XCTFail("past the window the code is the server's again")
        }
    }

    func testAServerTrustCodeNeedsAPassARequestAndNoResponse() throws {
        let handler = try makeHandler(Clock())
        handler.recordTrustPassed(taskIdentifier: 1)
        handler.recordCertificateRequest(taskIdentifier: 2)
        handler.recordTrustPassed(taskIdentifier: 3)
        handler.recordCertificateRequest(taskIdentifier: 3)
        let cases: [(Int, Bool, String)] = [(1, false, "a pass but no request"), (2, false, "a request but no pass"),
                                            (3, true, "a response arrived")]
        for (task, responded, label) in cases {
            guard case .serverCertificateUntrusted? = handler.classify(urlError(-1202), taskIdentifier: task, responded: responded)
                    as? RelayClientError else {
                return XCTFail(label)
            }
        }
    }

    func testARelayClientErrorPassesThrough() throws {
        let handler = try makeHandler(Clock())
        handler.recordCertificateRequest(taskIdentifier: 1)
        guard case .operationCancelled? = handler.classify(RelayClientError.operationCancelled,
                                                           taskIdentifier: 1, responded: false) as? RelayClientError else {
            return XCTFail("already classified")
        }
    }
}

/// The stopped state and the keep-alive task, under one lock (work item 17367, round 3 finding 2).
final class HostKeepAliveControlTests: XCTestCase {

    private func idleTask() -> Task<Void, Never> {
        Task { try? await Task.sleep(nanoseconds: 60_000_000_000) }
    }

    func testAStopKindEndsTheLoopAndBlocksARestart() {
        let control = HostKeepAliveControl()
        XCTAssertTrue(control.start { idleTask() })
        XCTAssertTrue(control.noteStopKind())
        XCTAssertFalse(control.noteStopKind(), "already stopped")
        XCTAssertFalse(control.isRunning)
        XCTAssertFalse(control.start { idleTask() }, "no loop while stopped")
        XCTAssertFalse(control.isRunning)
    }

    func testARelayAnswerOrARepairedPoolRestartsTheLoop() {
        let control = HostKeepAliveControl()
        control.noteStopKind()
        XCTAssertTrue(control.noteRelayAnswered { idleTask() })
        XCTAssertTrue(control.isRunning)
        XCTAssertFalse(control.isStopped)
        XCTAssertFalse(control.noteRelayAnswered { idleTask() }, "nothing to clear")

        control.noteStopKind()
        XCTAssertTrue(control.start(clearingStop: true) { idleTask() })
        XCTAssertTrue(control.isRunning)
        control.stop()
    }

    func testAnIdentityChangeRepairsATokenIssuedUnderAnotherOrUnknownIdentity() {
        let control = HostKeepAliveControl()
        control.recordTokenIdentity("aa")
        XCTAssertFalse(control.identityChanged(to: "aa") { idleTask() }, "same key, same token")
        XCTAssertFalse(control.needsIdentityRepair)
        XCTAssertTrue(control.identityChanged(to: "bb") { idleTask() })
        XCTAssertTrue(control.identityChanged(to: nil) { idleTask() }, "unknown key")
        control.recordTokenIdentity(nil)
        XCTAssertTrue(control.identityChanged(to: "aa") { idleTask() }, "token issued with no identity")

        XCTAssertTrue(control.beginIdentityRepair())
        XCTAssertFalse(control.beginIdentityRepair(), "one repair at a time")
        XCTAssertTrue(control.needsIdentityRepair, "callers wait while it runs")
        control.endIdentityRepair()
        XCTAssertFalse(control.needsIdentityRepair)
        control.markIdentityRepairPending()
        XCTAssertTrue(control.needsIdentityRepair, "a failed repair is tried again")
    }

    func testAChangeDuringARepairIsRepairedAgain() {
        let control = HostKeepAliveControl()
        control.recordTokenIdentity("aa")
        control.identityChanged(to: "bb") { idleTask() }
        XCTAssertTrue(control.beginIdentityRepair())
        control.identityChanged(to: "cc") { idleTask() }
        control.endIdentityRepair()
        XCTAssertTrue(control.needsIdentityRepair)
        XCTAssertTrue(control.beginIdentityRepair())
    }

    func testAnIdentityChangeEndsTheStoppedState() {
        let control = HostKeepAliveControl()
        control.recordTokenIdentity("aa")
        control.noteStopKind()
        control.identityChanged(to: "aa") { idleTask() }
        XCTAssertFalse(control.isStopped)
        XCTAssertTrue(control.isRunning, "no repair due, so the loop starts again")
        control.stop()

        control.noteStopKind()
        control.identityChanged(to: "bb") { idleTask() }
        XCTAssertFalse(control.isStopped)
        XCTAssertFalse(control.isRunning, "the repair starts it")
    }

    /// A stop and a restart racing from different queues never leave the loop running stopped.
    func testAStopAndARestartRacingLeaveAConsistentState() async {
        for _ in 0..<200 {
            let control = HostKeepAliveControl()
            control.start { idleTask() }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { control.noteStopKind() }
                group.addTask { control.noteRelayAnswered { Task { try? await Task.sleep(nanoseconds: 60_000_000_000) } } }
                group.addTask { control.start { Task { try? await Task.sleep(nanoseconds: 60_000_000_000) } } }
            }
            XCTAssertFalse(control.isStopped && control.isRunning, "running while stopped")
            control.stop()
        }
    }
}

/// The control plane surfaces the TLS kinds instead of a pairing failure string.
final class ControlPlaneTLSErrorTests: XCTestCase {

    private struct ThrowingClient: RelayHTTPClient {
        let error: Error
        func data(for request: URLRequest) async throws -> (Data, URLResponse) { throw error }
        func makeStreamingSession(delegate: URLSessionDelegate, delegateQueue: OperationQueue?) -> URLSession {
            URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: delegateQueue)
        }
    }

    private struct RefusingClient: RelayHTTPClient {
        let header: String?
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            var headers = ["Content-Type": "text/plain"]
            headers["X-MTE-Relay-Error"] = header
            let response = HTTPURLResponse(url: request.url!, statusCode: 484, httpVersion: nil, headerFields: headers)!
            return (Data(), response)
        }
        func makeStreamingSession(delegate: URLSessionDelegate, delegateQueue: OperationQueue?) -> URLSession {
            URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: delegateQueue)
        }
    }

    private var token: Token {
        get throws { try Token((1...40).map { UInt8($0) }) }
    }

    func testDiscoveryThrowsATLSKindUnchanged() async {
        let refused = RelayClientError.clientCertificateRefused(reason: "handshake_refused", message: "handshake_refused: x")
        do {
            _ = try await PairingHelper.verifyRelayServer(hostUrl: "https://relay.invalid",
                                                          currentClientId: "",
                                                          httpClient: ThrowingClient(error: refused))
            XCTFail("discovery cannot succeed")
        } catch {
            guard case .clientCertificateRefused("handshake_refused", _)? = error as? RelayClientError else {
                return XCTFail("expected the refusal unchanged, got \(error)")
            }
        }
    }

    func testPairingThrowsATLSKindUnchanged() async throws {
        let untrusted = RelayClientError.serverCertificateUntrusted("untrusted")
        do {
            try await PairingHelper.addPairs(hostUrl: "https://relay.invalid",
                                             token: try token,
                                             pairs: [],
                                             mteHelper: MteHelper(),
                                             httpClient: ThrowingClient(error: untrusted))
            XCTFail("pairing cannot succeed")
        } catch {
            guard case .serverCertificateUntrusted? = error as? RelayClientError else {
                return XCTFail("expected the trust failure unchanged, got \(error)")
            }
        }
    }

    func testAKeepAliveReturnsTheTLSKindAndOtherFailuresWithTheirStatus() async throws {
        let refused = RelayClientError.clientCertificateRefused(reason: "handshake_refused", message: "m")
        let tlsResult = await PairingHelper.keepAlive(hostUrl: "https://relay.invalid",
                                                      token: try token,
                                                      httpClient: ThrowingClient(error: refused))
        guard case .failure(let error) = tlsResult, case .clientCertificateRefused? = error as? RelayClientError else {
            return XCTFail("expected the refusal, got \(tlsResult)")
        }

        let plain = await PairingHelper.keepAlive(hostUrl: "https://relay.invalid",
                                                  token: try token,
                                                  httpClient: ThrowingClient(error: URLError(.notConnectedToInternet)))
        guard case .failure(let other) = plain, let local = other as? RelayStringError else {
            return XCTFail("expected a relay string error, got \(plain)")
        }
        XCTAssertNil(local.answeredStatus, "no answer arrived")
        XCTAssertFalse(Host.isStopKind(other))

        let answered = await PairingHelper.keepAlive(hostUrl: "https://relay.invalid",
                                                     token: try token,
                                                     httpClient: RefusingClient(header: "484 target_forbidden"))
        guard case .failure(let refusal) = answered else { return XCTFail("\(answered)") }
        XCTAssertEqual((refusal as? RelayStringError)?.answeredStatus, 484)
    }

    func testAuthAndPairFailuresCarryTheStatusTheRelayAnswered() async throws {
        do {
            _ = try await PairingHelper.verifyRelayServer(hostUrl: "https://relay.invalid", currentClientId: "",
                                                          httpClient: RefusingClient(header: "484 target_forbidden"))
            XCTFail("discovery cannot succeed")
        } catch {
            XCTAssertEqual((error as? RelayStringError)?.answeredStatus, 484, "\(error)")
        }
        do {
            try await PairingHelper.addPairs(hostUrl: "https://relay.invalid", token: try token, pairs: [],
                                             mteHelper: MteHelper(),
                                             httpClient: ThrowingClient(error: URLError(.networkConnectionLost)))
            XCTFail("pairing cannot succeed")
        } catch {
            XCTAssertNotNil(error as? RelayStringError, "\(error)")
            XCTAssertNil((error as? RelayStringError)?.answeredStatus, "no answer arrived")
        }
    }

    func testA484CertificateReasonWithOnlyTheHeaderIsARefusal() async {
        do {
            _ = try await PairingHelper.verifyRelayServer(hostUrl: "https://relay.invalid",
                                                          currentClientId: "",
                                                          httpClient: RefusingClient(header: "484 client_cert_forbidden"))
            XCTFail("discovery cannot succeed")
        } catch {
            guard case .clientCertificateRefused("client_cert_forbidden", let message)? = error as? RelayClientError else {
                return XCTFail("expected client_cert_forbidden, got \(error)")
            }
            XCTAssertEqual(message, "client_cert_forbidden: the relay does not allow this client certificate on this host")
        }
    }

    func testAnother484ReasonStaysARelayFailure() async {
        do {
            _ = try await PairingHelper.verifyRelayServer(hostUrl: "https://relay.invalid",
                                                          currentClientId: "",
                                                          httpClient: RefusingClient(header: "484 target_forbidden"))
            XCTFail("discovery cannot succeed")
        } catch {
            XCTAssertFalse((error as? RelayClientError)?.isTLSKind ?? false, "\(error)")
            XCTAssertTrue(error.localizedDescription.contains("484 target_forbidden"), error.localizedDescription)
        }
    }

    func testTheFreshnessGateHandsEveryWaiterTheSameError() async {
        let gate = HostFreshnessGate()
        let refused = RelayClientError.clientCertificateRefused(reason: "handshake_refused", message: "m")
        async let first = gate.run {
            try? await Task.sleep(nanoseconds: 200_000_000)
            return refused
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        async let second = gate.run { nil }
        let results = await [first, second]
        for result in results {
            guard case .clientCertificateRefused? = result as? RelayClientError else {
                return XCTFail("every waiter gets the run's error, got \(String(describing: result))")
            }
        }
    }

    func testADataPath484CertificateReasonIsARefusalAndKeepsThePair() async {
        let released = Counter()
        let outcome = await StreamingRelayStatusHandler().handle(
            context: StreamingRelayStatusContext(statusCode: 484, disposition: .surfaceOnly, message: "authz_revoked"),
            replacePair: { _ in .pairReplaceFailed(0) },
            performFullRepair: { _ in .fullRepairCatastrophic(0) },
            releasePair: { await released.increment() })
        guard case .clientCertificateRefused("authz_revoked", let message) = outcome else {
            return XCTFail("expected authz_revoked, got \(outcome)")
        }
        XCTAssertTrue(message.hasPrefix("authz_revoked: "), message)
        let count = await released.value
        XCTAssertEqual(count, 1, "a stop reason leaves the pair intact")

        let other = await StreamingRelayStatusHandler().handle(
            context: StreamingRelayStatusContext(statusCode: 484, disposition: .surfaceOnly, message: "target_forbidden"),
            replacePair: { _ in .pairReplaceFailed(0) },
            performFullRepair: { _ in .fullRepairCatastrophic(0) },
            releasePair: {})
        guard case .relayStatus(let code, let reason) = other, code == 484, reason == "target_forbidden" else {
            return XCTFail("expected relayStatus, got \(other)")
        }
    }

    private actor Counter {
        private(set) var value = 0
        func increment() { value += 1 }
    }

    func testAStopKindDiscardsThePairWithoutAReplacement() {
        var discarded: [String] = []
        var repaired: [String] = []
        let finalizer = ReservedPairFinalizer(releasePair: { _ in },
                                              discardPair: { discarded.append($0) },
                                              persistStates: {},
                                              scheduleRepair: { repaired.append($0) })
        finalizer.finalize(pairId: "p", shouldReusePair: false, requestReplacement: false)
        XCTAssertEqual(discarded, ["p"])
        XCTAssertTrue(repaired.isEmpty, "no pairing against a server that refuses")
    }
}
