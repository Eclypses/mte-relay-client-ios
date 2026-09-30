import Foundation

public enum RelayClientError: Error, LocalizedError {
    /// Values for `requestTooLarge`'s `measuring`.
    public static let measuringBody = "request body"
    public static let measuringFrame = "encrypted request"

    case licenseCheckFailed
    case invalidServerURL
    case invalidRequestURL
    case invalidURLComponents
    case hostResolutionFailed
    case requestPreparationFailed
    /// A caller-supplied option is invalid. The message names the field and the problem.
    case invalidConfiguration(String)
    case pairCapacityExhausted(Int)
    case encodingFailed
    case decodingFailed
    case networkFailure
    case invalidRelayResponse
    case fileWriteFailed(String)
    case operationCancelled
    case operationTimedOut(TimeInterval)
    case pairingFailed(String)
    case statePersistenceFailed(String)
    case pairReplaced(Int)
    case pairReplaceFailed(Int)
    case fullRepairSuccess(Int)
    case fullRepairCatastrophic(Int)
    case relayStatus(Int, String?)
    case logReadFailed
    /// The relay speaks a protocol, or uses cryptographic parameters, this SDK cannot work
    /// with. The message names both sides, so it says what has to change.
    case incompatibleRelay(String)
    /// The request is larger than the relay will accept. Nothing was sent.
    ///
    /// - Parameters:
    ///   - sizeBytes: what was measured — see `measuring`.
    ///   - limitBytes: the relay's limit.
    ///   - measuring: whether `sizeBytes` is the caller's body or the encrypted frame built
    ///     from it. The limit applies to the frame, so a body just under the limit can still
    ///     be too large; the caller cannot work that out without being told.
    case requestTooLarge(sizeBytes: Int, limitBytes: Int, measuring: String)
    /// A header name that is not an RFC 7230 token.
    ///
    /// Header names are carried inside the encrypted metadata and set on the relay's *upstream*
    /// request, so an invalid one is invisible on this side: the frame encodes and sends, and the
    /// relay answers 502 with nothing to say which header caused it.
    case invalidHeaderName(String)
    /// The relay answered, but not with a frame — a plain 400, 502 or similar.
    ///
    /// Not an MTE error and not grounds to touch the pair: the relay rejected the request before
    /// any decoder ran, or something in front of it answered instead. The status is the relay's.
    case relayRejectedRequest(statusCode: Int)
    case underlying(String)

    public var errorDescription: String? {
        switch self {
        case .licenseCheckFailed:
            return "MTE license check failed."
        case .invalidServerURL:
            return "Server URL is invalid."
        case .invalidRequestURL:
            return "Request URL is invalid."
        case .invalidURLComponents:
            return "Unable to create URL components."
        case .hostResolutionFailed:
            return "Unable to resolve relay host from request."
        case .requestPreparationFailed:
            return "Unable to prepare relay request."
        case .invalidConfiguration(let message):
            return message
        case .pairCapacityExhausted(let maxPairs):
            return "No relay pairs became available before the capacity wait expired. Host is saturated at \(maxPairs) pairs."
        case .encodingFailed:
            return "Unable to encode relay payload."
        case .decodingFailed:
            return "Unable to decode relay payload."
        case .networkFailure:
            return "Network request failed."
        case .invalidRelayResponse:
            return "Relay response is missing required metadata."
        case .fileWriteFailed(let path):
            return "Unable to write downloaded file to \(path)."
        case .operationCancelled:
            return "Operation was cancelled."
        case .operationTimedOut(let seconds):
            return "Operation timed out after \(seconds) seconds."
        case .pairingFailed(let reason):
            return "Pairing failed: \(reason)"
        case .statePersistenceFailed(let reason):
            return "Unable to persist MTE state: \(reason)"
        case .pairReplaced(let statusCode):
            return "Relay pair was replaced after relay status \(statusCode). Caller may retry the request."
        case .pairReplaceFailed(let statusCode):
            return "Relay pair replacement failed after relay status \(statusCode). Pool may be degraded until a later recovery succeeds."
        case .fullRepairSuccess(let statusCode):
            return "Relay full repair completed after relay status \(statusCode). Caller may retry the request."
        case .fullRepairCatastrophic(let statusCode):
            return "Relay full repair failed catastrophically after relay status \(statusCode)."
        case .relayStatus(let statusCode, let message):
            return message.map { "Relay returned status \(statusCode): \($0)" } ?? "Relay returned status \(statusCode)."
        case .incompatibleRelay(let message):
            return message
        case .requestTooLarge(let sizeBytes, let limitBytes, let measuring):
            var message = "The \(measuring) is \(sizeBytes) bytes; the relay accepts at most "
            message += "\(limitBytes). Nothing was sent."
            if measuring == RelayClientError.measuringFrame {
                message += " Encryption adds overhead, so a body at the limit does not fit inside it."
            }
            return message
        case .relayRejectedRequest(let statusCode):
            return "The relay answered \(statusCode) rather than an encrypted frame. "
                + "The request did not reach the origin and the pair is unaffected."
        case .invalidHeaderName(let name):
            var message = "\"\(name)\" is not a valid HTTP header name; the relay would reject "
            message += "the upstream request it is set on. RFC 7230 allows letters, digits and "
            message += "!#$%&'*+-.^_`|~."
            return message
        case .logReadFailed:
            return "No log file found."
        case .underlying(let reason):
            return reason
        }
    }

    static func from(_ error: Error) -> RelayClientError {
        if let relayError = error as? RelayClientError {
            return relayError
        }
        return .underlying(error.localizedDescription)
    }
}
