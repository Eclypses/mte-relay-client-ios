import Network
import XCTest
@testable import Relay
@testable import RelayWire

/// Client certificate rows against an in process mutual TLS server (work item 17367).
///
/// Every row starts its own server on a fresh port, so a TLS session cached for one row cannot
/// resume into the next and skip the verify block it asserts on. Rows that print `MTLS_DIAG`
/// lines record the raw `URLError` codes for the iOS version CI ran.
final class MutualTLSInProcessTests: XCTestCase {

    private var servers: [MutualTLSServer] = []

    override func tearDown() {
        servers.forEach { $0.stop() }
        servers.removeAll()
        super.tearDown()
    }

    // MARK: Helpers

    private func startServer(refuse: Set<Data> = [],
                             maxVersion: tls_protocol_version_t? = nil,
                             behavior: MutualTLSServer.Behavior? = nil) async throws -> (MutualTLSServer, URL) {
        let server = MutualTLSServer(identity: try MTLSFixtures.secIdentity("server"),
                                     clientCA: try MTLSFixtures.ca,
                                     refuse: refuse,
                                     maxVersion: maxVersion,
                                     behavior: behavior ?? .http { _, _ in
                                         (200, ["Content-Type": "text/plain"], Data("ok".utf8))
                                     })
        servers.append(server)
        return (server, try await server.start())
    }

    private func client(_ identity: RelayClientIdentity?,
                        anchors: [SecCertificate]? = nil,
                        trustTestCA: Bool = true) throws -> URLSessionRelayHTTPClient {
        let testCA = try MTLSFixtures.ca
        let trusted = trustTestCA ? (anchors ?? [testCA]) : anchors
        return URLSessionRelayHTTPClient(tls: RelayTLSOptions(clientIdentity: identity,
                                                              trustedCertificates: trusted))
    }

    /// Runs one GET on a plain session whose delegate is the library's handler, so the raw
    /// error stays visible next to its classification.
    private func rawRun(_ url: URL, _ handler: RelayTLSChallengeHandler) async -> (raw: Error?, classified: Error?) {
        let session = URLSession(configuration: URLSessionRelayHTTPClient.relayDefault(),
                                 delegate: handler,
                                 delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let identifier = TaskIdentifier()
        return await withCheckedContinuation { continuation in
            let task = session.dataTask(with: url) { _, response, error in
                let classified = error.map {
                    handler.classify($0, taskIdentifier: identifier.value, responded: response != nil)
                }
                continuation.resume(returning: (error, classified))
            }
            identifier.value = task.taskIdentifier
            task.resume()
        }
    }

    private func assertHandshakeRefused(_ error: Error?,
                                        _ context: String,
                                        file: StaticString = #filePath,
                                        line: UInt = #line) {
        guard case .clientCertificateRefused(let reason, let message)? = error as? RelayClientError else {
            return XCTFail("\(context): expected clientCertificateRefused, got \(String(describing: error))",
                           file: file, line: line)
        }
        XCTAssertEqual(reason, RelayClientError.handshakeRefused, context, file: file, line: line)
        XCTAssertTrue(message.hasPrefix("handshake_refused: "), message, file: file, line: line)
    }

    // MARK: Identity presented

    func testTheServerSeesTheConfiguredIdentity() async throws {
        let (server, url) = try await startServer()
        let relayClient = try client(try MTLSFixtures.identity("client"))

        let (data, response) = try await relayClient.data(for: URLRequest(url: url))

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "ok")
        XCTAssertEqual(server.handshakes.last?.leaf, try MTLSFixtures.leaf("client"))
        XCTAssertEqual(server.handshakes.last?.accepted, true)
    }

    // MARK: N0, N1 and rotation

    /// One method, so N0 always runs first: its result decides how N1 and rotation are read.
    ///
    /// N0 is a control. One session the test builds (not the library's TLS path) makes two
    /// requests on two connections. One verify call means the server resumes and the client
    /// offers a session within one `URLSession`, so N1 and rotation are decisive. Two calls mean
    /// no resumption was observed, from either side, and N1 and rotation prove nothing about
    /// isolation on CI ("inconclusive on CI"). If N1 also shows one call, URLSessions share the
    /// TLS session cache and rotation is checked for the Decision 9 behavior instead.
    func testResumptionControlThenIsolationThenRotation() async throws {
        let clientIdentity = try MTLSFixtures.identity("client")
        let clientLeaf = try MTLSFixtures.leaf("client")
        let secondLeaf = try MTLSFixtures.leaf("second")

        // N0 on server 1.
        let (s1, url1) = try await startServer()
        let resolved = try clientIdentity.resolve()
        let control = FixedIdentityDelegate(credential: URLCredential(identity: resolved.identity,
                                                                      certificates: nil,
                                                                      persistence: .forSession),
                                            anchor: try MTLSFixtures.ca)
        let session = URLSession(configuration: URLSessionRelayHTTPClient.relayDefault(),
                                 delegate: control,
                                 delegateQueue: nil)
        _ = try await session.data(for: URLRequest(url: url1.appendingPathComponent("n0-1")))
        _ = try await session.data(for: URLRequest(url: url1.appendingPathComponent("n0-2")))
        session.finishTasksAndInvalidate()
        XCTAssertEqual(s1.connectionCount, 2, "N0 needs two connections; the second request reused the first")
        let n0 = s1.handshakes.count

        // N1 on server 2: two library calls, each on its own URLSession.
        let (s2, url2) = try await startServer()
        let library = try client(clientIdentity)
        _ = try await library.data(for: URLRequest(url: url2.appendingPathComponent("n1-1")))
        _ = try await library.data(for: URLRequest(url: url2.appendingPathComponent("n1-2")))
        XCTAssertEqual(s2.connectionCount, 2)
        let n1 = s2.handshakes.count

        let branch: String
        switch (n0, n1) {
        case (1, 2): branch = "decisive: the server resumes, and the library's sessions do not share a TLS session"
        case (1, 1): branch = "URLSessions share the TLS session cache"
        case (2, _): branch = "inconclusive on CI: no resumption observed in the control"
        default: branch = "unexpected"
        }
        MTLSFixtures.report(self, "N0 verify calls \(n0) for 2 connections; N1 verify calls \(n1); \(branch)")
        XCTAssertTrue([1, 2].contains(n0), "N0 made \(n0) verify calls")
        XCTAssertTrue([1, 2].contains(n1), "N1 made \(n1) verify calls")
        if n0 == 2 {
            XCTAssertEqual(n1, 2, "no resumption in the control, so none in the library either")
        }
        let sharedCache = n0 == 1 && n1 == 1

        // Rotation on server 3: the next control plane call and the next streaming session.
        let (s3, url3) = try await startServer()
        let rotating = try client(clientIdentity)
        _ = try await rotating.data(for: URLRequest(url: url3.appendingPathComponent("before")))
        XCTAssertEqual(s3.handshakes.last?.leaf, clientLeaf)
        let second = try MTLSFixtures.identity("second")
        XCTAssertTrue(rotating.tls?.setIdentity(second) ?? false)

        let verifiesBefore = s3.handshakes.count
        _ = try await rotating.data(for: URLRequest(url: url3.appendingPathComponent("after")))
        let streamed = try await openStream(rotating, url3.appendingPathComponent("stream"))
        XCTAssertNotNil(streamed.response, "the streaming session reached the server")

        if sharedCache {
            MTLSFixtures.report(self, "rotation under a shared cache: \(s3.handshakes.count - verifiesBefore) new verify calls")
            XCTAssertEqual(s3.handshakes.count, verifiesBefore,
                           "Decision 9: a resumed connection keeps the old identity, so no verify call runs")
        } else {
            XCTAssertEqual(s3.handshakes.count, verifiesBefore + 2,
                           "the control plane call and the streaming session each did a full handshake")
            XCTAssertEqual(s3.handshakes.suffix(2).map(\.leaf), [secondLeaf, secondLeaf],
                           "both connections after the change presented second")
        }
    }

    /// Opens a `RelayServerSentEventStream` through the client and waits for it to finish.
    private func openStream(_ relayClient: URLSessionRelayHTTPClient,
                            _ url: URL) async throws -> (response: URLResponse?, error: Error?) {
        let handler = try relayClient.makeChallengeHandler()
        let stream = RelayServerSentEventStream(hostUrl: url.absoluteString,
                                                mteHelper: MteHelper(),
                                                streamId: UUID(),
                                                httpClient: relayClient,
                                                tlsHandler: handler)
        let result = StreamResult()
        stream.resultDelegate = result
        let outcome: (response: URLResponse?, error: Error?) = await withCheckedContinuation { continuation in
            result.onComplete = { continuation.resume(returning: ($0, $1)) }
            stream.openStream(request: URLRequest(url: url), pairId: PairId.random().text)
        }
        // The stream holds its result delegate weakly.
        withExtendedLifetime((stream, result)) {}
        return outcome
    }

    // MARK: Refusals under TLS 1.3 and TLS 1.2

    func testNoIdentityIsHandshakeRefusedUnderTLS13() async throws {
        try await assertRefusal(row: "R1 no identity", identity: nil, refuseClient: false, maxVersion: nil)
    }

    func testNoIdentityIsHandshakeRefusedUnderTLS12() async throws {
        try await assertRefusal(row: "R1 no identity", identity: nil, refuseClient: false, maxVersion: .TLSv12)
    }

    func testARefusedIdentityIsHandshakeRefusedUnderTLS13() async throws {
        try await assertRefusal(row: "refused identity", identity: try MTLSFixtures.identity("client"),
                                refuseClient: true, maxVersion: nil)
    }

    func testARefusedIdentityIsHandshakeRefusedUnderTLS12() async throws {
        try await assertRefusal(row: "refused identity", identity: try MTLSFixtures.identity("client"),
                                refuseClient: true, maxVersion: .TLSv12)
    }

    func testAnIdentityFromAnotherCAIsHandshakeRefusedUnderTLS13() async throws {
        try await assertRefusal(row: "other-ca-client", identity: try MTLSFixtures.identity("other-ca-client"),
                                refuseClient: false, maxVersion: nil)
    }

    func testAnIdentityFromAnotherCAIsHandshakeRefusedUnderTLS12() async throws {
        try await assertRefusal(row: "other-ca-client", identity: try MTLSFixtures.identity("other-ca-client"),
                                refuseClient: false, maxVersion: .TLSv12)
    }

    /// The raw run records the codes; the library run on a fresh server asserts what the app sees.
    private func assertRefusal(row: String,
                               identity: RelayClientIdentity?,
                               refuseClient: Bool,
                               maxVersion: tls_protocol_version_t?,
                               file: StaticString = #filePath,
                               line: UInt = #line) async throws {
        let version = maxVersion == nil ? "TLS 1.3" : "TLS 1.2"
        let refuse: Set<Data> = refuseClient ? [try MTLSFixtures.leaf("client")] : []

        let (_, rawURL) = try await startServer(refuse: refuse, maxVersion: maxVersion)
        let handler = try XCTUnwrap(try client(identity).makeChallengeHandler())
        let run = await rawRun(rawURL, handler)
        MTLSFixtures.report(self, "\(row), \(version): \(MTLSFixtures.describe(run.raw))")
        assertHandshakeRefused(run.classified, "\(row), \(version), raw run", file: file, line: line)

        let (server, url) = try await startServer(refuse: refuse, maxVersion: maxVersion)
        do {
            _ = try await client(identity).data(for: URLRequest(url: url))
            XCTFail("\(row), \(version): the call succeeded", file: file, line: line)
        } catch {
            assertHandshakeRefused(error, "\(row), \(version), library call", file: file, line: line)
        }
        XCTAssertTrue(server.requestLines.isEmpty, "no request reached the server", file: file, line: line)
    }

    // MARK: Trust (T1)

    func testTrustedCertificatesTrustTheServerAndTheSystemTrustDoesNot() async throws {
        let (_, url) = try await startServer()
        let identity = try MTLSFixtures.identity("client")

        let (_, response) = try await client(identity).data(for: URLRequest(url: url))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)

        do {
            _ = try await client(identity, trustTestCA: false).data(for: URLRequest(url: url))
            XCTFail("the system does not trust the test CA")
        } catch {
            guard case .serverCertificateUntrusted? = error as? RelayClientError else {
                return XCTFail("expected serverCertificateUntrusted, got \(error)")
            }
        }
    }

    func testTrustedCertificatesThatDoNotIssueTheServerAreUntrusted() async throws {
        let (server, url) = try await startServer()
        do {
            _ = try await client(try MTLSFixtures.identity("client"), anchors: [try MTLSFixtures.otherCA])
                .data(for: URLRequest(url: url))
            XCTFail("the other CA did not issue the server certificate")
        } catch {
            guard case .serverCertificateUntrusted(let message)? = error as? RelayClientError else {
                return XCTFail("expected serverCertificateUntrusted, got \(error)")
            }
            XCTAssertTrue(message.contains("server_certificate_untrusted"), message)
        }
        XCTAssertTrue(server.requestLines.isEmpty)
    }

    // MARK: Unavailable and keychain identities (U1, A3)

    func testAnAbsentKeychainIdentityFailsBeforeAnyConnection() async throws {
        let (server, url) = try await startServer()
        let label = "relay-tests-absent-\(UUID().uuidString)"
        do {
            _ = try await client(.keychain(label: label)).data(for: URLRequest(url: url))
            XCTFail("an absent keychain label cannot be presented")
        } catch {
            guard case .clientIdentityUnavailable(let message)? = error as? RelayClientError else {
                return XCTFail("expected clientIdentityUnavailable, got \(error)")
            }
            XCTAssertTrue(message.hasPrefix("The client identity \(label) could not be loaded: "), message)
            XCTAssertFalse((error as? RelayClientError)?.isStopKind ?? true, "the next call tries again")
        }
        XCTAssertEqual(server.connectionCount, 0, "nothing was sent")
    }

    /// Needs a keychain, which an unsigned SPM test bundle does not have (-34018); skipped there.
    func testAKeychainIdentityIsPresented() async throws {
        let identity = try MTLSFixtures.secIdentity("second")
        let label = "relay-tests-\(UUID().uuidString)"
        let attributes: [String: Any] = [kSecValueRef as String: identity, kSecAttrLabel as String: label]
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecMissingEntitlement {
            throw XCTSkip("no keychain in an unsigned test bundle (-34018); A3 runs in conformance/ on a Mac")
        }
        XCTAssertEqual(status, errSecSuccess)
        defer {
            let query: [String: Any] = [kSecClass as String: kSecClassIdentity, kSecAttrLabel as String: label]
            SecItemDelete(query as CFDictionary)
        }
        let (server, url) = try await startServer()
        _ = try await client(.keychain(label: label)).data(for: URLRequest(url: url))
        XCTAssertEqual(server.handshakes.last?.leaf, try MTLSFixtures.leaf("second"))
    }

    // MARK: 484 refusals

    private static let refusalReasons = [
        RelayClientError.clientCertRequired, RelayClientError.clientCertForbidden, RelayClientError.authzRevoked,
    ]

    private func refusal(_ reason: String) -> MutualTLSServer.Behavior {
        .http { _, _ in
            let payload = ErrorFrame(code: 484, reason: reason, message: "server says \(reason)").bytes
            let frame = Envelope(kind: .error, length: UInt32(payload.count)).bytes + payload
            return (484, ["X-MTE-Relay-Error": "484 \(reason)", "Content-Type": "application/octet-stream"],
                    Data(frame))
        }
    }

    func testControlPlane484ReasonsAreClientCertificateRefused() async throws {
        for reason in Self.refusalReasons {
            let (_, url) = try await startServer(behavior: refusal(reason))
            do {
                _ = try await PairingHelper.verifyRelayServer(hostUrl: url.absoluteString,
                                                              currentClientId: "",
                                                              httpClient: try client(try MTLSFixtures.identity("client")))
                XCTFail("\(reason): discovery succeeded")
            } catch {
                guard case .clientCertificateRefused(let got, let message)? = error as? RelayClientError else {
                    XCTFail("\(reason): expected clientCertificateRefused, got \(error)")
                    continue
                }
                XCTAssertEqual(got, reason)
                XCTAssertEqual(message, "\(reason): server says \(reason)", "the ERROR frame's message")
            }
        }
    }

    func testStreaming484ReasonsAreClientCertificateRefused() async throws {
        for reason in Self.refusalReasons {
            let (_, url) = try await startServer(behavior: refusal(reason))
            let result = try await openStream(try client(try MTLSFixtures.identity("client")), url)
            let parsed = try XCTUnwrap(HostRepairCoordinator().refusal(in: result.response), reason)
            XCTAssertEqual(parsed.code, 484)
            XCTAssertEqual(parsed.disposition, .surfaceOnly, "a stop reason leaves the pair alone")
            let outcome = await StreamingRelayStatusHandler().handle(
                context: StreamingRelayStatusContext(statusCode: parsed.code,
                                                    disposition: parsed.disposition,
                                                    message: parsed.reason),
                replacePair: { _ in .pairReplaceFailed(0) },
                performFullRepair: { _ in .fullRepairCatastrophic(0) },
                releasePair: {})
            guard case .clientCertificateRefused(let got, _) = outcome else {
                XCTFail("\(reason): expected clientCertificateRefused, got \(outcome)")
                continue
            }
            XCTAssertEqual(got, reason)
            XCTAssertTrue(outcome.isStopKind)
        }
    }

    // MARK: M1 and M1r

    /// M1: the server accepts the certificate, reads a slow upload for 15 s and closes. That is
    /// past the 10 s window from the certificate request, so it stays a network error.
    func testADropPastTheRefusalWindowIsANetworkError() async throws {
        let (_, url) = try await startServer(behavior: .drain(seconds: 15))
        let handler = try XCTUnwrap(try client(try MTLSFixtures.identity("client")).makeChallengeHandler())
        let outcome = try await SlowUpload.run(url: url, handler: handler)

        MTLSFixtures.report(self, "M1: \(MTLSFixtures.describe(outcome.raw)) after \(outcome.elapsed)")
        XCTAssertNotNil(outcome.raw, "the server closed mid upload")
        XCTAssertGreaterThan(outcome.elapsed, RelayTLSChallengeHandler.refusalWindow)
        XCTAssertFalse((outcome.classified as? RelayClientError)?.isStopKind ?? false,
                       "a drop past the window is not a refusal: \(String(describing: outcome.classified))")
    }

    /// M1r, the positive twin: the server refuses the leaf while the client streams.
    func testARefusalDuringASlowUploadIsHandshakeRefused() async throws {
        let (_, url) = try await startServer(refuse: [try MTLSFixtures.leaf("client")], behavior: .drain(seconds: 15))
        let handler = try XCTUnwrap(try client(try MTLSFixtures.identity("client")).makeChallengeHandler())
        let outcome = try await SlowUpload.run(url: url, handler: handler)

        MTLSFixtures.report(self, "M1r: \(MTLSFixtures.describe(outcome.raw)), certificate request to failure \(outcome.elapsed)")
        assertHandshakeRefused(outcome.classified, "M1r")
    }

    // MARK: Delegates and fixtures

    func testNoLibraryDelegateImplementsTheSessionLevelChallenge() {
        let sessionLevel = NSSelectorFromString("URLSession:didReceiveChallenge:completionHandler:")
        let taskLevel = NSSelectorFromString("URLSession:task:didReceiveChallenge:completionHandler:")
        let delegates: [NSObject.Type] = [RelayTLSChallengeHandler.self, RelayServerSentEventStream.self,
                                     FileStreamUpload.self, FileStreamDownload.self]
        for type in delegates {
            XCTAssertFalse(type.instancesRespond(to: sessionLevel),
                           "\(type) would take connection level challenges away from the task level method")
            XCTAssertTrue(type.instancesRespond(to: taskLevel), "\(type) must answer TLS challenges")
        }
    }

    func testTheServerCertificateIsNotNearExpiry() throws {
        let text = String(decoding: try MTLSFixtures.data("server-not-after.txt"), as: UTF8.self)
        let notAfter = Date(timeIntervalSince1970: try XCTUnwrap(TimeInterval(text.trimmingCharacters(in: .whitespacesAndNewlines))))
        XCTAssertGreaterThan(notAfter.timeIntervalSinceNow, 30 * 86400,
                             "the test server certificate expires within 30 days; run scripts/make_mtls_fixtures.sh")
    }
}

/// Answers the client certificate challenge with a fixed identity and trusts one anchor. The
/// N0 control's own delegate, outside the library's TLS path.
private final class FixedIdentityDelegate: NSObject, URLSessionTaskDelegate {
    let credential: URLCredential
    let anchor: SecCertificate

    init(credential: URLCredential, anchor: SecCertificate) {
        self.credential = credential
        self.anchor = anchor
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodClientCertificate:
            completionHandler(.useCredential, credential)
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = challenge.protectionSpace.serverTrust else {
                return completionHandler(.cancelAuthenticationChallenge, nil)
            }
            SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            if SecTrustEvaluateWithError(trust, nil) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

/// A task identifier set after the task is made and read in its completion handler.
private final class TaskIdentifier: @unchecked Sendable {
    var value = -1
}

/// Records how a `RelayServerSentEventStream` finished.
private final class StreamResult: RelayServerSentEventResultDelegate {
    var onComplete: ((URLResponse?, Error?) -> Void)?

    func relayServerSentEventOpened(response: URLResponse, streamId: UUID) {}
    func relayServerSentEventData(_ data: Data, streamId: UUID) {}
    func relayServerSentEventCompleted(response: URLResponse?, error: Error?, streamId: UUID,
                                       pairId: String?, didDeliverData: Bool) {
        onComplete?(response, error)
        onComplete = nil
    }
}

/// An upload shaped like `FileStreamUpload`: a bound stream written at 1 KiB per second, the
/// challenge forwarded to the library's handler, `classify` in `didCompleteWithError`, and the
/// delegate queue `.main`.
private final class SlowUpload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Outcome {
        let raw: Error?
        let classified: Error?
        /// From the latest certificate request to the failure.
        let elapsed: Duration
    }

    private let handler: RelayTLSChallengeHandler
    private let input: InputStream
    private let output: OutputStream
    private let writer = DispatchQueue(label: "SlowUpload")
    private var timer: DispatchSourceTimer?
    private var written = 0
    private var requestedAt: ContinuousClock.Instant?
    private var finish: ((Outcome) -> Void)?

    private init(handler: RelayTLSChallengeHandler) {
        self.handler = handler
        var inputOrNil: InputStream?
        var outputOrNil: OutputStream?
        Stream.getBoundStreams(withBufferSize: 65536, inputStream: &inputOrNil, outputStream: &outputOrNil)
        input = inputOrNil!
        output = outputOrNil!
    }

    static func run(url: URL, handler: RelayTLSChallengeHandler) async throws -> Outcome {
        let upload = SlowUpload(handler: handler)
        let session = URLSession(configuration: URLSessionRelayHTTPClient.relayDefault(),
                                 delegate: upload,
                                 delegateQueue: .main)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url.appendingPathComponent("upload"))
        request.httpMethod = "POST"
        return await withCheckedContinuation { continuation in
            upload.finish = { continuation.resume(returning: $0) }
            upload.output.open()
            upload.startWriting()
            session.uploadTask(withStreamedRequest: request).resume()
        }
    }

    private func startWriting() {
        let timer = DispatchSource.makeTimerSource(queue: writer)
        let chunk = [UInt8](repeating: 0x61, count: 1024)
        timer.schedule(deadline: .now(), repeating: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, self.written < 30, self.output.hasSpaceAvailable else { return }
            _ = chunk.withUnsafeBufferPointer { self.output.write($0.baseAddress!, maxLength: chunk.count) }
            self.written += 1
        }
        self.timer = timer
        timer.resume()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        completionHandler(input)
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate {
            requestedAt = .now
        }
        handler.handle(challenge, taskIdentifier: task.taskIdentifier, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        timer?.cancel()
        writer.sync { output.close() }
        let elapsed = requestedAt.map { $0.duration(to: .now) } ?? .zero
        let classified = error.map { handler.classify($0, task: task) }
        finish?(Outcome(raw: error, classified: classified, elapsed: elapsed))
        finish = nil
    }
}
