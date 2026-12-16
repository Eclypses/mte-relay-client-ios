import CryptoKit
import Foundation
import Security

/// The client certificate and private key the relay presents when a server asks for one.
///
/// Build it with ``pkcs12(_:password:)``, ``keychain(label:accessGroup:)`` or
/// ``identity(_:certificates:)`` and pass it in ``RelayTLSOptions``. A keychain reference is read
/// again before every call, so a renewed certificate stored under the same label needs no call.
public struct RelayClientIdentity: @unchecked Sendable, Equatable {

    enum Source {
        case pkcs12(SecIdentity, intermediates: [SecCertificate], leaf: Data, label: String)
        case keychain(label: String, accessGroup: String?)
        case identity(SecIdentity, certificates: [SecCertificate])
    }

    let source: Source

    /// A PKCS#12 file's bytes and password, read at once.
    ///
    /// The file's intermediate certificates go with the leaf; the leaf and a self signed root
    /// are left out. Older iOS versions read only the legacy algorithms; the error text gives the
    /// `openssl` export that every supported version reads.
    ///
    /// - Throws: ``RelayClientError/invalidConfiguration(_:)`` when the password is wrong, the data
    ///   cannot be read, or it holds no private key.
    public static func pkcs12(_ data: Data, password: String) throws -> RelayClientIdentity {
        let options = [kSecImportExportPassphrase as String: password] as CFDictionary
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options, &items)
        switch status {
        case errSecSuccess:
            break
        case errSecAuthFailed:
            throw RelayClientError.invalidConfiguration(PKCS12Text.wrongPassword)
        default:
            throw RelayClientError.invalidConfiguration(PKCS12Text.readFailure(Self.describe(status)))
        }
        for item in (items as? [[String: Any]]) ?? [] {
            guard let raw = item[kSecImportItemIdentity as String],
                  CFGetTypeID(raw as CFTypeRef) == SecIdentityGetTypeID() else { continue }
            let identity = raw as! SecIdentity
            guard let leaf = Self.leafCertificate(of: identity) else { continue }
            let leafData = SecCertificateCopyData(leaf) as Data
            let chain = (item[kSecImportItemCertChain as String] as? [SecCertificate]) ?? []
            let intermediates = chain.filter {
                SecCertificateCopyData($0) as Data != leafData && !Self.isSelfSigned($0)
            }
            let label = (item[kSecImportItemLabel as String] as? String)
                ?? (SecCertificateCopySubjectSummary(leaf) as String?) ?? "PKCS#12"
            return RelayClientIdentity(source: .pkcs12(identity, intermediates: intermediates,
                                                       leaf: leafData, label: label))
        }
        throw RelayClientError.invalidConfiguration(PKCS12Text.noKey)
    }

    /// A `kSecClassIdentity` item with this `kSecAttrLabel`, in the app's own keychain access
    /// groups. Identities installed by a configuration profile are in Apple's group and not
    /// reachable; ship those as PKCS#12 or store them with `SecItemAdd`.
    public static func keychain(label: String, accessGroup: String? = nil) -> RelayClientIdentity {
        RelayClientIdentity(source: .keychain(label: label, accessGroup: accessGroup))
    }

    /// An identity the app already holds. `certificates` are intermediates; leave the leaf out.
    public static func identity(_ identity: SecIdentity, certificates: [SecCertificate] = []) -> RelayClientIdentity {
        RelayClientIdentity(source: .identity(identity, certificates: certificates))
    }

    /// Compares PKCS#12 identities by leaf certificate, keychain references by label and access
    /// group, and `SecIdentity` values with `CFEqual`.
    public static func == (lhs: RelayClientIdentity, rhs: RelayClientIdentity) -> Bool {
        switch (lhs.source, rhs.source) {
        case let (.pkcs12(_, _, a, _), .pkcs12(_, _, b, _)):
            return a == b
        case let (.keychain(a, groupA), .keychain(b, groupB)):
            return a == b && groupA == groupB
        case let (.identity(a, _), .identity(b, _)):
            return CFEqual(a, b)
        default:
            return false
        }
    }

    /// The name error messages use.
    var label: String {
        switch source {
        case .pkcs12(_, _, _, let label): return label
        case .keychain(let label, _): return label
        case .identity(let identity, _):
            return Self.leafCertificate(of: identity).flatMap { SecCertificateCopySubjectSummary($0) as String? }
                ?? "SecIdentity"
        }
    }

    /// SHA-256 hex of the leaf certificate, or nil for a keychain reference, which is unknown
    /// until it is read.
    var key: String? {
        switch source {
        case .pkcs12(_, _, let leaf, _):
            return Self.sha256Hex(leaf)
        case .keychain:
            return nil
        case .identity(let identity, _):
            return Self.leafCertificate(of: identity).map { Self.sha256Hex(SecCertificateCopyData($0) as Data) }
        }
    }

    /// Loads the identity for one call. Throws ``RelayClientError/clientIdentityUnavailable(_:)``.
    func resolve() throws -> ResolvedClientIdentity {
        switch source {
        case let .pkcs12(identity, intermediates, leaf, _):
            return ResolvedClientIdentity(identity: identity, certificates: intermediates, key: Self.sha256Hex(leaf))
        case let .identity(identity, certificates):
            guard let leaf = Self.leafCertificate(of: identity) else {
                throw Self.unavailable(label, "the SecIdentity has no certificate")
            }
            return ResolvedClientIdentity(identity: identity, certificates: certificates,
                                          key: Self.sha256Hex(SecCertificateCopyData(leaf) as Data))
        case let .keychain(label, accessGroup):
            var query: [String: Any] = [
                kSecClass as String: kSecClassIdentity,
                kSecAttrLabel as String: label,
                kSecReturnRef as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            if let accessGroup {
                query[kSecAttrAccessGroup as String] = accessGroup
            }
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            guard status == errSecSuccess else {
                throw Self.unavailable(label, Self.keychainDetail(status))
            }
            guard let item, CFGetTypeID(item) == SecIdentityGetTypeID() else {
                throw Self.unavailable(label, "the keychain item is not an identity")
            }
            let identity = item as! SecIdentity
            guard let leaf = Self.leafCertificate(of: identity) else {
                throw Self.unavailable(label, "the keychain identity has no certificate")
            }
            return ResolvedClientIdentity(identity: identity, certificates: [],
                                          key: Self.sha256Hex(SecCertificateCopyData(leaf) as Data))
        }
    }

    private static func unavailable(_ label: String, _ detail: String) -> RelayClientError {
        .clientIdentityUnavailable("The client identity \(label) could not be loaded: \(detail).")
    }

    private static func keychainDetail(_ status: OSStatus) -> String {
        switch status {
        case errSecItemNotFound:
            return "no identity has this label in the app's keychain access groups (errSecItemNotFound)"
        case errSecInteractionNotAllowed:
            return "the keychain is locked and the item is readable only while the device is unlocked (errSecInteractionNotAllowed)"
        case errSecMissingEntitlement:
            return "the app has no keychain entitlement for this access group (errSecMissingEntitlement)"
        default:
            return describe(status)
        }
    }

    static func describe(_ status: OSStatus) -> String {
        let text = SecCopyErrorMessageString(status, nil) as String? ?? "unknown status"
        return "OSStatus \(status), \(text.trimmingCharacters(in: CharacterSet(charactersIn: ".")))"
    }

    static func leafCertificate(of identity: SecIdentity) -> SecCertificate? {
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess else { return nil }
        return certificate
    }

    private static func isSelfSigned(_ certificate: SecCertificate) -> Bool {
        guard let subject = SecCertificateCopyNormalizedSubjectSequence(certificate),
              let issuer = SecCertificateCopyNormalizedIssuerSequence(certificate) else { return false }
        return (subject as Data) == (issuer as Data)
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// An identity loaded for one call: the `SecIdentity`, its intermediates, and its leaf's key.
struct ResolvedClientIdentity: @unchecked Sendable {
    let identity: SecIdentity
    let certificates: [SecCertificate]
    let key: String
}

/// The PKCS#12 error text, the same on every platform.
enum PKCS12Text {
    static let wrongPassword = "The PKCS#12 password is wrong."
    static let noKey = "The PKCS#12 data holds no private key with its certificate."

    static func readFailure(_ detail: String) -> String {
        "Could not read the PKCS#12 data (\(detail)). The password may be wrong, or the file may use PBES2 "
            + "or AES encryption or a SHA256 MAC, which older iOS and Android versions cannot read. Export it "
            + "with: openssl pkcs12 -export -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1 "
            + "-in client.crt -inkey client.key -certfile ca.crt -out client.p12"
    }
}
