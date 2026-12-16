import Foundation

/// Switch for the advisory warnings the relay emits when what the server reports disagrees
/// with how the client is configured — a header named in `unencryptedHeaders` that the relay
/// will not forward to the origin, a keep-alive interval longer than the server's session
/// timeout, cookies disabled against a relay that forwards them.
///
/// None of these stop a request. They describe a configuration that will not do what the
/// caller appears to expect, and the caller may have no way to change the server side, so
/// they are silenceable. Each is emitted once per subject per session regardless.
///
/// On by default: the conditions they describe are silent otherwise, and the failure they
/// lead to — a header that never arrives, pairs that expire between requests — surfaces far
/// from its cause.
public enum RelayWarnings {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _enabled = true

    public static var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _enabled }
        set { lock.lock(); _enabled = newValue; lock.unlock() }
    }
}
