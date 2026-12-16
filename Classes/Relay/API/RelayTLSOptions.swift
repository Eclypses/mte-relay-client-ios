import Foundation
import Security

/// Client certificate and trust settings for ``URLSessionRelayHTTPClient/init(configuration:tls:)``.
///
/// The identity is presented only when a server asks for a certificate, so a client with one
/// still works against servers that do not. The trusted certificates are fixed for the client's
/// life; change the identity with ``Relay/setClientIdentity(_:)``.
public struct RelayTLSOptions: @unchecked Sendable, Equatable {
    /// The certificate and key to present, or nil to present none.
    public var clientIdentity: RelayClientIdentity?
    /// The only anchors this client trusts for relay hosts. Nil or empty uses the system's trust.
    public var trustedCertificates: [SecCertificate]?

    public init(clientIdentity: RelayClientIdentity? = nil, trustedCertificates: [SecCertificate]? = nil) {
        self.clientIdentity = clientIdentity
        self.trustedCertificates = trustedCertificates
    }

    /// Trusted certificates compare as sets of DER bytes, and nil equals empty.
    public static func == (lhs: RelayTLSOptions, rhs: RelayTLSOptions) -> Bool {
        lhs.clientIdentity == rhs.clientIdentity && lhs.hasSameTrust(as: rhs)
    }

    func hasSameTrust(as other: RelayTLSOptions) -> Bool {
        Self.derSet(trustedCertificates) == Self.derSet(other.trustedCertificates)
    }

    /// The anchors to evaluate against, or nil for the system's trust.
    var anchors: [SecCertificate]? {
        guard let trustedCertificates, !trustedCertificates.isEmpty else { return nil }
        return trustedCertificates
    }

    private static func derSet(_ certificates: [SecCertificate]?) -> Set<Data> {
        Set((certificates ?? []).map { SecCertificateCopyData($0) as Data })
    }
}
