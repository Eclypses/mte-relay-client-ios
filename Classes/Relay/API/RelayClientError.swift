import Foundation

public enum RelayClientError: Error, LocalizedError {
    /// Values for `requestTooLarge`'s `measuring`.
    public static let measuringBody = "request body"
    /// No longer produced: the relay counts the plaintext body, not the encrypted frame.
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
    /// Not produced: a decode failure on the relay arrives as `pairReplaced(473)` or
    /// `pairReplaceFailed(473)`. Kept so existing `switch` statements compile.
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
    ///   - sizeBytes: the caller's body, or a streamed upload's declared `Content-Length` --
    ///     the number the relay counts.
    ///   - limitBytes: the relay's limit. A body exactly at it is sent.
    ///   - measuring: `measuringBody`.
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
    /// The server refused this client's certificate, or required one that was not presented.
    ///
    /// `reason` is ``clientCertRequired``, ``clientCertForbidden`` or ``authzRevoked``, which the
    /// relay answered with HTTP 484, or ``handshakeRefused``, which the client concluded from a TLS
    /// handshake the server ended after asking for a certificate. `message` starts with the reason.
    /// After this the relay sends nothing to that server on its own until a call gets an answer
    /// from it or ``Relay/setClientIdentity(_:)`` runs. Retrying with the same identity fails the
    /// same way.
    case clientCertificateRefused(reason: String, message: String)
    /// A client identity is set but could not be loaded, so nothing was sent. The message names
    /// the identity and the keychain status. The next call reads the identity again.
    case clientIdentityUnavailable(String)
    /// The server's certificate failed this client's trust check: the trusted certificates in
    /// ``RelayTLSOptions``, or the system's when none are set. A host name mismatch is one too.
    case serverCertificateUntrusted(String)

    /// `clientCertificateRefused` reasons.
    public static let clientCertRequired = "client_cert_required"
    public static let clientCertForbidden = "client_cert_forbidden"
    public static let authzRevoked = "authz_revoked"
    public static let handshakeRefused = "handshake_refused"

    public var errorDescription: String? {
        switch self {
        case .licenseCheckFailed:
            return MteLicense.failureDescription ?? "MTE license check failed."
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
        case .clientCertificateRefused(_, let message):
            return message
        case .clientIdentityUnavailable(let message):
            return message
        case .serverCertificateUntrusted(let message):
            return message
        }
    }

    static func from(_ error: Error) -> RelayClientError {
        if let relayError = error as? RelayClientError {
            return relayError
        }
        return .underlying(error.localizedDescription)
    }

    /// The three client certificate and trust kinds, which the control plane passes through
    /// unchanged rather than folding into a pairing failure.
    var isTLSKind: Bool {
        switch self {
        case .clientCertificateRefused, .clientIdentityUnavailable, .serverCertificateUntrusted:
            return true
        default:
            return false
        }
    }

    /// The kinds that stop background traffic to an origin. An unavailable identity is not one:
    /// a device unlock fixes it, and the next call reads the identity again.
    var isStopKind: Bool {
        switch self {
        case .clientCertificateRefused, .serverCertificateUntrusted:
            return true
        default:
            return false
        }
    }

    /// The relay's 484 refusal of a client certificate, or nil for any other code or reason.
    static func certificateRefusal(code: Int, reason: String?, serverMessage: String?) -> RelayClientError? {
        guard code == 484, let reason else { return nil }
        let fallback: String
        switch reason {
        case clientCertRequired:
            fallback = "the relay requires a client certificate for this host and none was presented"
        case clientCertForbidden:
            fallback = "the relay does not allow this client certificate on this host"
        case authzRevoked:
            fallback = "the relay revoked the authorization of this client certificate"
        default:
            return nil
        }
        let text = serverMessage.flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        return .clientCertificateRefused(reason: reason, message: "\(reason): \(text)")
    }
}
