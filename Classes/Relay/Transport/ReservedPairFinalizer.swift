import Foundation

struct ReservedPairFinalizer {
    let releasePair: (String) -> Void
    let discardPair: (String) -> Void
    let persistStates: () -> Void
    let scheduleRepair: (String) -> Void

    /// `requestReplacement` is false after a client certificate refusal or an untrusted server:
    /// the pair is still discarded, but no replacement is paired against a server that refuses.
    func finalize(pairId: String, shouldReusePair: Bool, requestReplacement: Bool = true) {
        if shouldReusePair {
            releasePair(pairId)
            persistStates()
            return
        }

        discardPair(pairId)
        persistStates()
        if requestReplacement {
            scheduleRepair(pairId)
        }
    }
}
