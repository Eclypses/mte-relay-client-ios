import Foundation

/// One origin's keep-alive task, its stopped state and the identity its token was issued under.
///
/// One lock covers all of them, so a stop arriving on a delegate queue and a restart arriving
/// from a relay answer cannot leave the loop running while the origin is stopped.
final class HostKeepAliveControl: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var stopped = false
    private var identityRepairPending = false
    private var identityRepairRunning = false
    private var tokenIdentityKey: String?

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return task != nil
    }

    /// True while an identity repair is due or running, so a caller waits for it instead of
    /// using the token it is replacing.
    var needsIdentityRepair: Bool {
        lock.lock()
        defer { lock.unlock() }
        return identityRepairPending || identityRepairRunning
    }

    /// Replaces the running loop with `make()`, unless the origin is stopped. `clearingStop`
    /// ends the stopped state first, for a pairing the relay just answered.
    @discardableResult
    func start(clearingStop: Bool = false, _ make: () -> Task<Void, Never>) -> Bool {
        lock.lock()
        if clearingStop { stopped = false }
        guard !stopped else {
            lock.unlock()
            return false
        }
        let old = task
        task = make()
        lock.unlock()
        old?.cancel()
        return true
    }

    func stop() {
        lock.lock()
        let old = task
        task = nil
        lock.unlock()
        old?.cancel()
    }

    /// Enters the stopped state and ends the loop. True when the origin was not stopped before.
    @discardableResult
    func noteStopKind() -> Bool {
        lock.lock()
        let first = !stopped
        stopped = true
        let old = task
        task = nil
        lock.unlock()
        old?.cancel()
        return first
    }

    /// Leaves the stopped state and starts the loop again. Nothing happens when not stopped.
    @discardableResult
    func noteRelayAnswered(_ make: () -> Task<Void, Never>) -> Bool {
        lock.lock()
        guard stopped else {
            lock.unlock()
            return false
        }
        stopped = false
        let old = task
        task = make()
        lock.unlock()
        old?.cancel()
        return true
    }

    /// The key of the identity in force when the relay issued the current token.
    func recordTokenIdentity(_ key: String?) {
        lock.lock()
        tokenIdentityKey = key
        lock.unlock()
    }

    /// A new identity is in force. Marks the token for repair when it was issued under another
    /// identity or an unknown one, and ends the stopped state. With no repair due, a stopped loop
    /// starts again; otherwise the repair starts it. Returns whether a repair is due.
    @discardableResult
    func identityChanged(to newKey: String?, _ make: () -> Task<Void, Never>) -> Bool {
        lock.lock()
        let repair = newKey == nil || tokenIdentityKey == nil || tokenIdentityKey != newKey
        if repair { identityRepairPending = true }
        let wasStopped = stopped
        stopped = false
        var old: Task<Void, Never>?
        if wasStopped && !repair {
            old = task
            task = make()
        }
        lock.unlock()
        old?.cancel()
        return repair
    }

    /// Takes the pending identity repair and marks it running until ``endIdentityRepair()``. A
    /// change made while it runs marks it pending again.
    func beginIdentityRepair() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard identityRepairPending else { return false }
        identityRepairPending = false
        identityRepairRunning = true
        return true
    }

    func endIdentityRepair() {
        lock.lock()
        identityRepairRunning = false
        lock.unlock()
    }

    func markIdentityRepairPending() {
        lock.lock()
        identityRepairPending = true
        lock.unlock()
    }
}
