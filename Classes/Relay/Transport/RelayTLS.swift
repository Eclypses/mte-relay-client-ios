import Foundation
import Security

/// The TLS options a client was built with and the identity in force now.
///
/// The anchors are fixed; the identity changes through ``setIdentity(_:)``. Each call or
/// operation takes a snapshot through ``makeHandler()``, so a change reaches the next one and
/// leaves calls in flight alone.
final class RelayTLSState: @unchecked Sendable {
    let anchors: [SecCertificate]?
    private let lock = NSLock()
    private var identity: RelayClientIdentity?
    private var generation: UInt64 = 0
    private var resolvedKey: String?

    init(options: RelayTLSOptions) {
        anchors = options.anchors
        identity = options.clientIdentity
    }

    var currentIdentity: RelayClientIdentity? {
        lock.lock()
        defer { lock.unlock() }
        return identity
    }

    /// False, and nothing changes, when `identity` equals the one in force.
    @discardableResult
    func setIdentity(_ identity: RelayClientIdentity?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard self.identity != identity else { return false }
        self.identity = identity
        generation += 1
        resolvedKey = nil
        return true
    }

    /// SHA-256 hex of the identity's leaf: known at once for PKCS#12 and `SecIdentity`, after the
    /// first read for a keychain reference. Nil while unknown or when no identity is set.
    func identityKey() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return identity?.key ?? resolvedKey
    }

    /// Loads the identity in force and builds the challenge handler for one call or operation.
    /// Throws ``RelayClientError/clientIdentityUnavailable(_:)`` before any connection exists.
    func makeHandler() throws -> RelayTLSChallengeHandler {
        lock.lock()
        let identity = self.identity
        let generation = self.generation
        lock.unlock()

        let resolved = try identity?.resolve()
        if let resolved {
            lock.lock()
            if self.generation == generation { resolvedKey = resolved.key }
            lock.unlock()
        }
        return RelayTLSChallengeHandler(identity: resolved, anchors: anchors)
    }
}

/// Answers the TLS challenges of one call or operation and classifies how it failed.
///
/// Only the task level challenge method is implemented. A session delegate without the session
/// level method gets connection level challenges, client certificate and server trust, through it.
final class RelayTLSChallengeHandler: NSObject, URLSessionTaskDelegate, @unchecked Sendable {

    /// A failure later than this after the server's certificate request is not a refusal.
    static let refusalWindow: Duration = .seconds(10)

    let hasIdentity: Bool
    private let credential: URLCredential?
    private let anchors: [SecCertificate]?
    private let now: @Sendable () -> ContinuousClock.Instant
    private let lock = NSLock()
    private var challengedAt: [Int: ContinuousClock.Instant] = [:]
    private var trustFailures: [Int: String] = [:]
    private var trustPassed: Set<Int> = []

    init(identity: ResolvedClientIdentity?,
         anchors: [SecCertificate]?,
         now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        hasIdentity = identity != nil
        // URLCredential traps on an empty certificates array, so no intermediates is nil.
        credential = identity.map {
            URLCredential(identity: $0.identity,
                          certificates: $0.certificates.isEmpty ? nil : $0.certificates,
                          persistence: .forSession)
        }
        self.anchors = anchors
        self.now = now
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handle(challenge, taskIdentifier: task.taskIdentifier, completionHandler: completionHandler)
    }

    /// The challenge answer, shared by the streaming classes that forward to this handler.
    func handle(_ challenge: URLAuthenticationChallenge,
                taskIdentifier: Int,
                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        switch challenge.protectionSpace.authenticationMethod {
        case NSURLAuthenticationMethodClientCertificate:
            recordCertificateRequest(taskIdentifier: taskIdentifier)
            if let credential {
                completionHandler(.useCredential, credential)
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = challenge.protectionSpace.serverTrust else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            if let anchors {
                evaluate(trust, host: challenge.protectionSpace.host, anchors: anchors,
                         taskIdentifier: taskIdentifier, completionHandler: completionHandler)
            } else {
                noteSystemTrust(trust, host: challenge.protectionSpace.host,
                                taskIdentifier: taskIdentifier, completionHandler: completionHandler)
            }
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }

    /// Evaluation can fetch revocation data, so it runs on a global queue rather than the
    /// delegate queue, which is main for uploads. SecTrustEvaluateAsyncWithError must be called on
    /// the queue it calls back on.
    private static let trustQueue = DispatchQueue.global(qos: .userInitiated)

    private func evaluate(_ trust: SecTrust,
                          host: String,
                          anchors: [SecCertificate],
                          taskIdentifier: Int,
                          completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        Self.trustQueue.async {
            SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString))
            SecTrustSetAnchorCertificates(trust, anchors as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            let status = SecTrustEvaluateAsyncWithError(trust, Self.trustQueue) { trust, trusted, error in
                if trusted {
                    self.recordTrustPassed(taskIdentifier: taskIdentifier)
                    completionHandler(.useCredential, URLCredential(trust: trust))
                } else {
                    self.recordTrustFailure(taskIdentifier: taskIdentifier,
                                            error.map { CFErrorCopyDescription($0) as String } ?? "trust evaluation failed")
                    completionHandler(.cancelAuthenticationChallenge, nil)
                }
            }
            if status != errSecSuccess {
                self.recordTrustFailure(taskIdentifier: taskIdentifier,
                                        "trust evaluation did not start (\(RelayClientIdentity.describe(status)))")
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }
    }

    /// System trust: evaluates the chain only to learn whether it passes, then leaves the
    /// decision to URLSession's default handling as before. A pass lets `classify` read a later
    /// `-1202` as the server refusing this client's certificate (TLS alert 42, which URLSession
    /// reports with the server trust code) rather than the server's certificate failing. A
    /// failure records nothing, so URLSession reports it exactly as it always has.
    private func noteSystemTrust(_ trust: SecTrust,
                                 host: String,
                                 taskIdentifier: Int,
                                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        Self.trustQueue.async {
            SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString))
            let status = SecTrustEvaluateAsyncWithError(trust, Self.trustQueue) { _, trusted, _ in
                if trusted { self.recordTrustPassed(taskIdentifier: taskIdentifier) }
                completionHandler(.performDefaultHandling, nil)
            }
            if status != errSecSuccess { completionHandler(.performDefaultHandling, nil) }
        }
    }

    /// Recorded before the challenge is cancelled, so the task's failure always finds it.
    private func recordTrustFailure(taskIdentifier: Int, _ detail: String) {
        lock.lock()
        trustFailures[taskIdentifier] = detail
        lock.unlock()
    }

    /// Recorded before the challenge is answered, so a later failure on the task always finds
    /// it. Internal for tests.
    func recordTrustPassed(taskIdentifier: Int) {
        lock.lock()
        trustPassed.insert(taskIdentifier)
        lock.unlock()
    }

    /// Records the latest certificate request for a task, so a task that opens a second
    /// connection is timed from its own handshake.
    func recordCertificateRequest(taskIdentifier: Int) {
        let instant = now()
        lock.lock()
        challengedAt[taskIdentifier] = instant
        lock.unlock()
    }

    func classify(_ error: Error, task: URLSessionTask) -> Error {
        classify(error, taskIdentifier: task.taskIdentifier, responded: task.response != nil)
    }

    /// One of the three TLS kinds, or `error` unchanged.
    ///
    /// A failure is `handshake_refused` when the server asked this task for a certificate, the
    /// failure came within ``refusalWindow`` of the latest request, no HTTP response arrived, and
    /// it is not a timeout, a cancel, a path error or another TLS kind. `-1205` and `-1206` skip
    /// the first two conditions only.
    ///
    /// A server trust code (`-1202` and the like) is `handshake_refused` too when this task's own
    /// evaluation already passed the server's certificate: a server refusing the client's
    /// certificate sends TLS alert 42, which URLSession reports with the same code as an
    /// untrusted server.
    func classify(_ error: Error, taskIdentifier: Int, responded: Bool) -> Error {
        if error is RelayClientError { return error }
        lock.lock()
        let requestedAt = challengedAt[taskIdentifier]
        let trustFailure = trustFailures[taskIdentifier]
        let passed = trustPassed.contains(taskIdentifier)
        lock.unlock()

        if let trustFailure {
            return RelayClientError.serverCertificateUntrusted(Self.untrustedMessage(trustFailure))
        }
        let nsError = error as NSError
        let code = nsError.domain == NSURLErrorDomain ? nsError.code : nil
        if let code, Self.untrustedCodes.contains(code) {
            if passed, !responded, let requestedAt, requestedAt.duration(to: now()) <= Self.refusalWindow {
                return refused(nsError)
            }
            return RelayClientError.serverCertificateUntrusted(Self.untrustedMessage(Self.describe(nsError)))
        }
        if responded { return error }
        if let code, Self.neverRefusalCodes.contains(code) { return error }
        if let code, Self.refusalCodes.contains(code) {
            return refused(nsError)
        }
        guard let requestedAt, requestedAt.duration(to: now()) <= Self.refusalWindow else { return error }
        return refused(nsError)
    }

    private func refused(_ error: NSError) -> RelayClientError {
        var message = "handshake_refused: the server asked for a client certificate and then ended the TLS handshake. "
        if hasIdentity {
            message += "It refused the identity this client presented: the certificate may be expired, revoked, "
                + "issued by a CA the server does not trust, or not allowed on this server."
        } else {
            message += "No client identity is set; set one in RelayTLSOptions or with Relay.setClientIdentity."
        }
        message += " (\(Self.describe(error)))"
        return .clientCertificateRefused(reason: RelayClientError.handshakeRefused, message: message)
    }

    private static func untrustedMessage(_ detail: String) -> String {
        "The server's certificate is not trusted by this client (server_certificate_untrusted): \(detail)"
    }

    private static func describe(_ error: NSError) -> String {
        "\(error.domain) \(error.code): \(error.localizedDescription)"
    }

    /// `serverCertificateHasBadDate`, `serverCertificateUntrusted`, `serverCertificateHasUnknownRoot`
    /// and `serverCertificateNotYetValid`.
    static let untrustedCodes: Set<Int> = [-1201, -1202, -1203, -1204]

    /// `clientCertificateRejected` and `clientCertificateRequired`.
    static let refusalCodes: Set<Int> = [-1205, -1206]

    /// A timeout, a cancel, and the path errors that are never a refusal: `notConnectedToInternet`,
    /// `internationalRoamingOff` and `dataNotAllowed`.
    static let neverRefusalCodes: Set<Int> = [
        NSURLErrorTimedOut, NSURLErrorCancelled, -1009, -1018, -1020,
    ]
}
