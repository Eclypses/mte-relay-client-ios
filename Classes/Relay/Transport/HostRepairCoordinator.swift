import Foundation
import RelayWire

enum RelayStatusRecoveryDisposition: Equatable {
    case perPairReplacement
    case fullRepair
    case transientBackoff
    case surfaceOnly
}

/// A refusal the relay itself generated, and the recovery its registry entry names.
struct RelayRefusal: Equatable {
    let code: Int
    let reason: String
    let disposition: RelayStatusRecoveryDisposition
}

struct HostRepairCoordinator {
    static let transientBackoffNanoseconds: UInt64 = 75_000_000

    /// The relay refusal a response carries, or nil when it is not one.
    ///
    /// Keyed on the registry **reason** from `X-MTE-Relay-Error`, never on the status, as the
    /// Android library does. 475 `invalid_client_id` means repair while 475 `unknown_key` means
    /// stop, and 477 `invalid_frame` leaves the pair intact while 477 `eof_before_end` means the
    /// relay poisoned it. The previous generation keyed on a 559...569 status range that a frame
    /// version 2 relay never sends, so no recovery ran at all.
    ///
    /// A non-2xx without the header has no reason, and the registry's rule for a reason this
    /// client does not know is the code's default action -- which is what the Android library
    /// applies. Only a default that acts on the pool counts here: a 470 whose header a proxy
    /// stripped still replaces its pair, while a code whose default is to surface it -- a
    /// proxy's 413, 502 or 503 -- returns nil, leaving the pair alone and the error as it was.
    func refusal(in response: URLResponse?) -> RelayRefusal? {
        guard let http = response as? HTTPURLResponse,
              !(200...299).contains(http.statusCode) else {
            return nil
        }
        guard let value = http.value(forHTTPHeaderField: RelayWire.RelayError.header),
              let error = RelayWire.RelayError.parseHeader(value) else {
            guard let action = RelayRegistry.defaultAction(for: http.statusCode) else { return nil }
            let disposition = Self.disposition(for: action)
            guard disposition != .surfaceOnly else { return nil }
            return RelayRefusal(code: http.statusCode, reason: "", disposition: disposition)
        }
        let action = RelayRegistry.action(code: error.code, reason: error.reason)
        return RelayRefusal(code: error.code,
                            reason: error.reason,
                            disposition: Self.disposition(for: action))
    }

    static func disposition(for action: RelayAction) -> RelayStatusRecoveryDisposition {
        switch action {
        case .replacePair, .retryOnceThenReplace:
            return .perPairReplacement
        case .fullRepair:
            return .fullRepair
        case .backOff, .backOffNotOwner:
            return .transientBackoff
        // surface, surfaceSecurity, reconnect, retrySame and stop leave the pool untouched: the
        // pair is intact and replacing it would discard working state for nothing.
        default:
            return .surfaceOnly
        }
    }
}
