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
    private let controlPlaneSession: URLSession

    /// - Parameter configuration: the configuration every relay session is built from.
    ///   Defaults to ``relayDefault()``.
    public init(configuration: URLSessionConfiguration = URLSessionRelayHTTPClient.relayDefault()) {
        // Copied so a caller mutating their configuration afterwards cannot change the
        // behaviour of a session already in flight.
        let copy = configuration.copy() as? URLSessionConfiguration ?? configuration
        self.configuration = copy
        self.controlPlaneSession = URLSession(configuration: copy)
    }

    /// The configuration relay traffic uses when the caller supplies none.
    ///
    /// Built from `.ephemeral`, which gives this client its own in-memory cookie storage.
    /// Cookies set against the relay host are therefore kept, and returned on every relay
    /// call — which is what a load balancer's affinity cookie needs, and what lets a session
    /// cookie set by an origin flow back through the relay — without being written to disk or
    /// mixed into `HTTPCookieStorage.shared` alongside the host app's own traffic.
    ///
    /// `waitsForConnectivity` matches what the streaming paths already set for themselves, so
    /// a request made just as the network returns waits rather than failing immediately.
    ///
    /// To share cookies with the rest of your app, pass a configuration based on `.default`.
    /// To send none, set `httpShouldSetCookies = false` on whatever you pass.
    public static func relayDefault() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = true
        return configuration
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await controlPlaneSession.data(for: request)
    }

    public func makeStreamingSession(delegate: URLSessionDelegate,
                                     delegateQueue: OperationQueue?) -> URLSession {
        URLSession(configuration: configuration, delegate: delegate, delegateQueue: delegateQueue)
    }
}
