import XCTest
@testable import Relay
@testable import RelayWire

private let refused = RelayClientError.clientCertificateRefused(reason: "handshake_refused",
                                                                message: "handshake_refused: test")
private let untrusted = RelayClientError.serverCertificateUntrusted("untrusted: test")

/// The stop, identity and freshness rules at the `Host` level (work item 17367), against a
/// scripted relay. Each test fails when the rule it names is removed.
final class HostStopRuleTests: XCTestCase {

    /// Answers each control plane path from a script, records every request, and reports the
    /// identity in force as `URLSessionRelayHTTPClient` does. An unscripted path gets no answer.
    private final class ScriptedRelay: RelayHTTPClient, RelayTLSIdentityKeyed, @unchecked Sendable {
        typealias Answer = @Sendable (URLRequest) async throws -> (Data, URLResponse)

        private let lock = NSLock()
        private var answers: [String: Answer] = [:]
        private var recorded: [URLRequest] = []
        private var key: String?

        init(identityKey: String? = nil) {
            key = identityKey
        }

        var tlsIdentityKey: String? {
            lock.lock()
            defer { lock.unlock() }
            return key
        }

        func rotate(to newKey: String?) {
            lock.lock()
            key = newKey
            lock.unlock()
        }

        func on(_ path: String, _ answer: @escaping Answer) {
            lock.lock()
            answers[path] = answer
            lock.unlock()
        }

        func requests(to path: String) -> [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return recorded.filter { $0.url?.path == path }
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            lock.lock()
            recorded.append(request)
            let answer = answers[request.url?.path ?? ""]
            lock.unlock()
            guard let answer else { throw URLError(.cannotConnectToHost) }
            return try await answer(request)
        }

        func makeStreamingSession(delegate: URLSessionDelegate, delegateQueue: OperationQueue?) -> URLSession {
            URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: delegateQueue)
        }

        static func status(_ code: Int, _ request: URLRequest) -> (Data, URLResponse) {
            (Data(), HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
        }

        static func auth(_ request: URLRequest) -> (Data, URLResponse) {
            (Data(TestFixtures.authResponseJSON.utf8),
             HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    /// Holds a scripted answer until the test opens it.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if isOpen {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        }

        func open() {
            lock.lock()
            isOpen = true
            let waiting = waiters
            waiters = []
            lock.unlock()
            waiting.forEach { $0.resume() }
        }
    }

    private var owner: Relay!

    override func setUp() async throws {
        // Licenses MTE, which pairing needs, and owns the hosts' delegates.
        owner = try await Relay(httpClient: NoopRelayHTTPClient())
    }

    private static func discovery(sessionTimeoutSeconds: Int? = nil) throws -> Discovery {
        var json = #"{"discoverySchema":1,"buildVersion":"5.0.0","frameVersions":[2],"features":[],"#
            + #""mteProfile":"","kyberStrength":1024,"sequenceWindow":-63,"timeWindow":1000,"#
            + #""maxFrameBytes":65536,"maxMessageBytes":1048576,"#
            + #""maxMetadataBytes":{"MKE":61439,"MTE":61439},"transports":["http"]"#
        if let sessionTimeoutSeconds {
            json += #","sessionTimeoutSeconds":\#(sessionTimeoutSeconds)"#
        }
        return try Discovery.parse(json + "}")
    }

    /// A host with a session as auth leaves it, its token issued under `identityKey`.
    private func makeHost(_ relay: RelayHTTPClient,
                          owner: Relay? = nil,
                          sessionTimeoutSeconds: Int? = nil,
                          identityKey: String? = "aa") async throws -> Host {
        let host = Host(unpairedHostUrl: "https://relay.invalid",
                        relay: owner ?? self.owner,
                        httpClient: relay,
                        settings: RelayHostSettings())
        try await host.installSessionForTesting(token: try Token.parse(TestFixtures.tokenText),
                                                discovery: try Self.discovery(sessionTimeoutSeconds: sessionTimeoutSeconds),
                                                identityKey: identityKey)
        return host
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    private func clientId(of request: URLRequest) -> String? {
        URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "clientId" }?.value
    }

    // MARK: Rotation (review finding 1)

    /// A rotation that lands while auth is in flight leaves the token recorded under the identity
    /// in force when auth started, so the rotation's mark repairs it instead of drawing a 475.
    func testATokenKeepsTheIdentityInForceWhenItsAuthStarted() async throws {
        let relay = ScriptedRelay(identityKey: "aa")
        relay.on(Discovery.endpoint) { [weak relay] request in
            relay?.rotate(to: "bb")
            return ScriptedRelay.auth(request)
        }
        let host = try await makeHost(relay, identityKey: "aa")

        await host.forceTokenRefreshForTesting()
        XCTAssertEqual(relay.requests(to: Discovery.endpoint).count, 1)
        host.identityChanged("bb")

        XCTAssertTrue(host.keepAliveForTesting.needsIdentityRepair, "the token was issued under aa")
    }

    func testATokenIssuedUnderTheSameIdentityNeedsNoRepair() async throws {
        let relay = ScriptedRelay(identityKey: "aa")
        relay.on(Discovery.endpoint) { ScriptedRelay.auth($0) }
        let host = try await makeHost(relay, identityKey: nil)

        await host.forceTokenRefreshForTesting()
        host.identityChanged("aa")

        XCTAssertFalse(host.keepAliveForTesting.needsIdentityRepair)
    }

    func testSetClientIdentityMarksEveryHostAndEndsItsStop() async throws {
        let client = try MTLSFixtures.identity("client")
        let relay = try await Relay(httpClient: URLSessionRelayHTTPClient(tls: RelayTLSOptions(clientIdentity: client)))
        let host = try await makeHost(ScriptedRelay(), owner: relay, identityKey: client.key)
        host.keepAliveForTesting.noteStopKind()
        await relay.registerHostForTesting(host, for: "https://relay.invalid")

        try await relay.setClientIdentity(try MTLSFixtures.identity("client"))
        XCTAssertFalse(host.keepAliveForTesting.needsIdentityRepair, "the identity in force is a no op")

        try await relay.setClientIdentity(try MTLSFixtures.identity("second"))
        XCTAssertTrue(host.keepAliveForTesting.needsIdentityRepair)
        XCTAssertFalse(host.keepAliveForTesting.isStopped)
    }

    // MARK: Identity repair and ensureFresh

    func testAFailedIdentityRepairThrowsTheRefusalStopsAndStaysDue() async throws {
        let relay = ScriptedRelay(identityKey: "bb")
        relay.on(Discovery.endpoint) { _ in throw refused }
        let host = try await makeHost(relay, identityKey: "aa")
        host.identityChanged("bb")

        do {
            try await host.ensureFresh()
            XCTFail("the repair cannot authenticate")
        } catch {
            guard case .clientCertificateRefused? = error as? RelayClientError else { return XCTFail("\(error)") }
        }

        let auth = relay.requests(to: Discovery.endpoint)
        XCTAssertEqual(auth.count, 1)
        XCTAssertNil(auth.first.flatMap(clientId(of:)), "the old token is dropped before auth")
        let token = await host.sessionForTesting().token
        XCTAssertNil(token)
        XCTAssertTrue(host.keepAliveForTesting.isStopped)
        XCTAssertTrue(host.keepAliveForTesting.needsIdentityRepair, "tried again on the next call")
    }

    func testAFailedRepairThatLeftNoTokenIsThrown() async throws {
        let relay = ScriptedRelay(identityKey: "bb")
        relay.on(Discovery.endpoint) { ScriptedRelay.status(503, $0) }
        let host = try await makeHost(relay, identityKey: "aa")
        host.identityChanged("bb")

        do {
            try await host.ensureFresh()
            XCTFail("no token is left to send with")
        } catch {
            XCTAssertFalse((error as? RelayClientError)?.isTLSKind ?? false, "\(error)")
        }
        let token = await host.sessionForTesting().token
        XCTAssertNil(token)
    }

    /// The pool renewal keeps the token, so only the TLS rule makes `ensureFresh` throw, and
    /// `rePairHost` does not authenticate again after a refused handshake.
    func testATLSFailureWhileRenewingThePoolIsThrownWithoutAnotherAuth() async throws {
        let relay = ScriptedRelay()
        relay.on(Discovery.pairEndpoint) { _ in throw untrusted }
        relay.on(Discovery.endpoint) { ScriptedRelay.auth($0) }
        let host = try await makeHost(relay, sessionTimeoutSeconds: 60)
        await host.backdatePoolRefreshForTesting(by: .seconds(120))

        do {
            try await host.ensureFresh()
            XCTFail("the renewal cannot pair")
        } catch {
            guard case .serverCertificateUntrusted? = error as? RelayClientError else { return XCTFail("\(error)") }
        }

        XCTAssertEqual(relay.requests(to: Discovery.pairEndpoint).count, 1)
        XCTAssertTrue(relay.requests(to: Discovery.endpoint).isEmpty, "one more auth is one more refused handshake")
        let token = await host.sessionForTesting().token
        XCTAssertNotNil(token)
        XCTAssertTrue(host.keepAliveForTesting.isStopped)
    }

    /// Stop rule 3: a control plane failure the relay answered with a status ends the stop. A
    /// failure that keeps the token is logged, not thrown.
    func testAControlPlaneStatusEndsTheStopAndKeepsTheCallGoing() async throws {
        let relay = ScriptedRelay()
        relay.on(Discovery.pairEndpoint) { ScriptedRelay.status(503, $0) }
        relay.on(Discovery.endpoint) { ScriptedRelay.status(503, $0) }
        let host = try await makeHost(relay, sessionTimeoutSeconds: 60)
        host.keepAliveForTesting.noteStopKind()
        await host.backdatePoolRefreshForTesting(by: .seconds(120))

        try await host.ensureFresh()

        XCTAssertEqual(relay.requests(to: Discovery.pairEndpoint).count, 1)
        XCTAssertEqual(relay.requests(to: Discovery.endpoint).count, 1, "a plain pairing failure authenticates again")
        XCTAssertFalse(host.keepAliveForTesting.isStopped, "the relay answered 503")
        XCTAssertTrue(host.keepAliveForTesting.isRunning)
    }

    /// Review finding 2: a call that arrives while the repair runs waits for it and gets its
    /// error, instead of passing the fast path with no token.
    func testACallDuringAnIdentityRepairWaitsForIt() async throws {
        let relay = ScriptedRelay(identityKey: "bb")
        let gate = Gate()
        relay.on(Discovery.endpoint) { _ in
            await gate.wait()
            throw refused
        }
        let host = try await makeHost(relay, identityKey: "aa")
        host.identityChanged("bb")

        let first = Task { try await host.ensureFresh() }
        try await waitUntil { !relay.requests(to: Discovery.endpoint).isEmpty }
        XCTAssertTrue(host.keepAliveForTesting.needsIdentityRepair, "running counts as due")
        await host.scheduleBackgroundPairRefillForTesting()
        XCTAssertNil(host.scheduleReplacementPairRepairForTesting(pairId: "during"))
        let second = Task { try await host.ensureFresh() }
        try await Task.sleep(nanoseconds: 200_000_000)
        gate.open()

        for task in [first, second] {
            do {
                try await task.value
                XCTFail("every caller gets the repair's error")
            } catch {
                guard case .clientCertificateRefused? = error as? RelayClientError else { return XCTFail("\(error)") }
            }
        }
        XCTAssertEqual(relay.requests(to: Discovery.endpoint).count, 1, "one repair")
        XCTAssertTrue(relay.requests(to: Discovery.pairEndpoint).isEmpty)
    }

    // MARK: Background traffic (review finding 3)

    func testAKeepAliveRefusedOnTheHandshakeStopsTheLoop() async throws {
        let relay = ScriptedRelay()
        relay.on(Discovery.keepaliveEndpoint) { _ in throw refused }
        let host = try await makeHost(relay)
        host.mteHelper.oweDrops(["owed"])
        host.keepAliveForTesting.start { Task { try? await Task.sleep(nanoseconds: 60_000_000_000) } }

        await host.sendKeepAliveForTesting()

        XCTAssertEqual(relay.requests(to: Discovery.keepaliveEndpoint).count, 1)
        XCTAssertTrue(host.keepAliveForTesting.isStopped)
        XCTAssertFalse(host.keepAliveForTesting.isRunning)
    }

    func testNoBackgroundPairingWhileStoppedOrARepairIsDue() async throws {
        let relay = ScriptedRelay()
        relay.on(Discovery.pairEndpoint) { ScriptedRelay.status(503, $0) }
        let host = try await makeHost(relay, identityKey: "aa")

        host.keepAliveForTesting.noteStopKind()
        await host.scheduleBackgroundPairRefillForTesting()
        XCTAssertNil(host.scheduleReplacementPairRepairForTesting(pairId: "stopped"))

        host.identityChanged("bb")
        XCTAssertFalse(host.keepAliveForTesting.isStopped)
        await host.scheduleBackgroundPairRefillForTesting()
        XCTAssertNil(host.scheduleReplacementPairRepairForTesting(pairId: "repairing"))

        XCTAssertTrue(relay.requests(to: Discovery.pairEndpoint).isEmpty)
    }

    func testBackgroundPairingRunsWhenNeitherApplies() async throws {
        let relay = ScriptedRelay()
        relay.on(Discovery.pairEndpoint) { ScriptedRelay.status(503, $0) }
        let host = try await makeHost(relay)

        await host.scheduleBackgroundPairRefillForTesting()
        XCTAssertEqual(relay.requests(to: Discovery.pairEndpoint).count, 1, "the refill")
        let replacement = try XCTUnwrap(host.scheduleReplacementPairRepairForTesting(pairId: "free"))
        await replacement.value
        XCTAssertEqual(relay.requests(to: Discovery.pairEndpoint).count, 2, "the replacement")
    }

    // MARK: Repair and outcomes

    func testAFullRepairRefusedOnTheHandshakeReturnsTheRefusal() async throws {
        let relay = ScriptedRelay()
        relay.on(Discovery.endpoint) { _ in throw untrusted }
        let host = try await makeHost(relay)

        let outcome = await host.performFullRepairForTesting(relayStatusCode: 475)

        guard case .serverCertificateUntrusted = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(relay.requests(to: Discovery.endpoint).count, 1)
    }

    /// Review finding 4: a stream that opened before the stop and dropped after it is no answer.
    func testOnlyACompletedCallOrAStatusEndsTheStop() async throws {
        let host = try await makeHost(ScriptedRelay())
        let response = HTTPURLResponse(url: URL(string: "https://relay.invalid/x")!, statusCode: 200,
                                       httpVersion: nil, headerFields: nil)
        host.keepAliveForTesting.noteStopKind()

        host.noteOutcome(response: response, error: URLError(.networkConnectionLost))
        host.noteFailure(RelayStringError(message: "no answer"))
        XCTAssertTrue(host.keepAliveForTesting.isStopped)

        host.noteOutcome(response: response, error: nil)
        XCTAssertFalse(host.keepAliveForTesting.isStopped)

        host.noteFailure(refused)
        host.noteFailure(RelayStringError(message: "answered", answeredStatus: 503))
        XCTAssertFalse(host.keepAliveForTesting.isStopped)
        XCTAssertTrue(host.keepAliveForTesting.isRunning)
        host.keepAliveForTesting.stop()
    }
}
