import Foundation

/// The one place relay traffic reaches the network.
///
/// Auth, pairing, buffered requests, event streams, uploads and downloads all go through a
/// client obtained here, so every relay call shares one `URLSessionConfiguration` — and
/// therefore one cookie store, one set of timeouts, and one place to attach anything else the
/// transport needs. Before this existed the injected client was never called: pairing used
/// `URLSession.shared` and each streaming path built its own session, so there was no single
/// point where transport behaviour could be set or observed.
///
/// Two members rather than one because `URLSession` accepts a delegate only at construction,
/// and the streaming paths read their responses incrementally through one. A conforming type
/// must build both from the same configuration, or the two halves of the transport will
/// disagree about cookies.
public protocol RelayHTTPClient: Sendable {

    /// Performs a one-shot request. Used for the control plane — verifying the relay and
    /// pairing — where the whole response is wanted at once.
    func data(for request: URLRequest) async throws -> (Data, URLResponse)

    /// Builds a session bound to `delegate`, for the paths that consume a response as it
    /// arrives: every relayed request, event streams, uploads and downloads.
    ///
    /// - Important: must share configuration, and therefore cookie storage, with
    ///   ``data(for:)``.
    func makeStreamingSession(delegate: URLSessionDelegate,
                              delegateQueue: OperationQueue?) -> URLSession
}

/// The default transport: one `URLSessionConfiguration`, one session for control-plane calls,
/// and delegate-bound sessions built from that same configuration for the streaming paths.
///
/// Supply your own configuration to control how relay traffic behaves on the wire — cookie
/// storage, timeouts, connectivity waiting — using the platform's own settings rather than
/// anything this library invents. In particular there is no "disable cookies" flag here:
/// `URLSessionConfiguration.httpShouldSetCookies` already says exactly that, and a second way
/// to say it could only disagree with the first.
public struct URLSessionRelayHTTPClient: RelayHTTPClient, @unchecked Sendable {
    // `URLSessionConfiguration` is a mutable class and so not `Sendable`. It is copied on the
    // way in and never mutated afterwards, which is what makes the unchecked conformance safe.
    private let configuration: URLSessionConfiguration
    private let controlPlane: ControlPlane

    private enum ControlPlane {
        /// One delegate free session for every control plane call.
        case shared(URLSession)
        /// A session per call with its own challenge handler.
        case perCall(RelayTLSState)
    }

    /// Set only by ``init(configuration:tls:)``.
    var tls: RelayTLSState? {
        if case .perCall(let state) = controlPlane { return state }
        return nil
    }

    /// - Parameter configuration: the configuration every relay session is built from.
    ///   Defaults to ``relayDefault()``.
    public init(configuration: URLSessionConfiguration = URLSessionRelayHTTPClient.relayDefault()) {
        // Copied so a caller mutating their configuration afterwards cannot change the
        // behaviour of a session already in flight.
        let copy = configuration.copy() as? URLSessionConfiguration ?? configuration
        self.configuration = copy
        self.controlPlane = .shared(URLSession(configuration: copy))
    }

    /// A client that presents a client certificate when a server asks for one, trusts only
    /// `tls.trustedCertificates` when set, and builds a new `URLSession` for every call and
    /// operation so a changed identity reaches the next connection.
    ///
    /// Pass it to ``Relay/init(httpClient:)``, then change the identity with
    /// ``Relay/setClientIdentity(_:)``. The trusted certificates are fixed for the client's life.
    public init(configuration: URLSessionConfiguration = URLSessionRelayHTTPClient.relayDefault(),
                tls: RelayTLSOptions) {
        let copy = configuration.copy() as? URLSessionConfiguration ?? configuration
        self.configuration = copy
        self.controlPlane = .perCall(RelayTLSState(options: tls))
    }

    /// The configuration relay traffic uses when the caller supplies none.
    ///
    /// Built from `.ephemeral`, which gives this client its own in-memory cookie storage.
    /// Cookies set against the relay host are therefore kept, and returned on every relay
    /// call — which is what a load balancer's affinity cookie needs, and what lets a session
    /// cookie set by an origin flow back through the relay — without being written to disk or
    /// mixed into `HTTPCookieStorage.shared` alongside the host app's own traffic.
    ///
    /// `waitsForConnectivity` is left false, as on `URLSession.shared`, so a request fails the
    /// way the caller's plain URLSession request did. Set true, a relay host that does not
    /// resolve counts as "no connectivity yet" and the request waits out the resource timeout
    /// -- seven days by default -- with no error, where Android fails in milliseconds. A caller
    /// that wants to wait for the network can pass a configuration that says so.
    ///
    /// `timeoutIntervalForRequest` -- how long a request may go without receiving data -- is
    /// raised from `.ephemeral`'s 60 seconds to ``relayIdleTimeout``. Every relayed request is
    /// one streamed response, so the 60 seconds ended any event stream that went quiet for a
    /// minute, although the relay keeps one open for its `idleTimeoutSeconds` (90 on
    /// Eclypses-hosted relays) and Android has no such limit. The relay, not the client, now
    /// decides when a quiet stream ends; a connection that died silently is still noticed.
    ///
    /// To share cookies with the rest of your app, pass a configuration based on `.default`.
    /// To send none, set `httpShouldSetCookies = false` on whatever you pass. A configuration
    /// you pass keeps its own timeouts.
    public static func relayDefault() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = relayIdleTimeout
        return configuration
    }

    /// Seconds a relayed request may go without data before the client gives up on it.
    public static let relayIdleTimeout: TimeInterval = 300

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let tls: RelayTLSState
        switch controlPlane {
        case .shared(let session):
            return try await session.data(for: request)
        case .perCall(let state):
            tls = state
        }
        let handler = try tls.makeHandler()
        let session = URLSession(configuration: configuration, delegate: handler, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let slot = TaskSlot()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: handler.classify(error,
                                                                       taskIdentifier: slot.identifier,
                                                                       responded: response != nil))
                    } else if let data, let response {
                        continuation.resume(returning: (data, response))
                    } else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                    }
                }
                slot.start(task)
            }
        } onCancel: {
            slot.cancel()
        }
    }

    public func makeStreamingSession(delegate: URLSessionDelegate,
                                     delegateQueue: OperationQueue?) -> URLSession {
        URLSession(configuration: configuration, delegate: delegate, delegateQueue: delegateQueue)
    }

    /// The challenge handler for one relayed call or operation, with the identity already
    /// loaded; nil without TLS options.
    func makeChallengeHandler() throws -> RelayTLSChallengeHandler? {
        try tls?.makeHandler()
    }

    /// SHA-256 hex of the identity in force, or nil while it is unknown or none is set.
    var tlsIdentityKey: String? {
        tls?.identityKey()
    }
}

/// A transport that knows the client identity in force, so a host can record the one each token
/// was issued under.
protocol RelayTLSIdentityKeyed {
    var tlsIdentityKey: String? { get }
}

extension URLSessionRelayHTTPClient: RelayTLSIdentityKeyed {}

/// Holds one control plane task so a cancel that arrives before it starts still cancels it.
private final class TaskSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    var identifier: Int {
        lock.lock()
        defer { lock.unlock() }
        return task?.taskIdentifier ?? -1
    }

    func start(_ task: URLSessionTask) {
        lock.lock()
        self.task = task
        let cancelled = self.cancelled
        lock.unlock()
        task.resume()
        if cancelled { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}
