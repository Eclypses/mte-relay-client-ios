import Foundation
import Security
import XCTest
@testable import Relay

/// The test PKI from `scripts/make_mtls_fixtures.sh`: a CA, a server identity for `localhost`,
/// client identities `client` and `second`, `client-modern` (OpenSSL 3 default PKCS#12) and
/// `other-ca-client` from another CA. Password `mte-test`.
enum MTLSFixtures {
    static let password = "mte-test"

    static func data(_ file: String) throws -> Data {
        let name = (file as NSString).deletingPathExtension
        let ext = (file as NSString).pathExtension
        guard let url = Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "mtls") else {
            throw MutualTLSServerError("missing fixture \(file); run scripts/make_mtls_fixtures.sh")
        }
        return try Data(contentsOf: url)
    }

    static func certificate(_ file: String) throws -> SecCertificate {
        guard let certificate = SecCertificateCreateWithData(nil, try data(file) as CFData) else {
            throw MutualTLSServerError("\(file) is not a DER certificate")
        }
        return certificate
    }

    static var ca: SecCertificate {
        get throws { try certificate("ca.der") }
    }

    static var otherCA: SecCertificate {
        get throws { try certificate("other-ca.der") }
    }

    /// A client identity from `<name>.p12`.
    static func identity(_ name: String) throws -> RelayClientIdentity {
        try RelayClientIdentity.pkcs12(try data("\(name).p12"), password: password)
    }

    /// The `SecIdentity` in `<name>.p12`, for the server side.
    static func secIdentity(_ name: String) throws -> SecIdentity {
        let resolved = try identity(name).resolve()
        return resolved.identity
    }

    /// The leaf certificate DER in `<name>.p12`.
    static func leaf(_ name: String) throws -> Data {
        guard let certificate = RelayClientIdentity.leafCertificate(of: try secIdentity(name)) else {
            throw MutualTLSServerError("\(name).p12 has no leaf")
        }
        return SecCertificateCopyData(certificate) as Data
    }

    /// The error, its `NSUnderlyingError` chain, and each level's CFStream domain and code.
    static func describe(_ error: Error?) -> String {
        guard let error else { return "no error" }
        var parts: [String] = []
        var current: NSError? = error as NSError
        while let level = current, parts.count < 6 {
            let streamDomain = level.userInfo["_kCFStreamErrorDomainKey"].map { "\($0)" } ?? "-"
            let streamCode = level.userInfo["_kCFStreamErrorCodeKey"].map { "\($0)" } ?? "-"
            parts.append("\(level.domain) \(level.code) (stream \(streamDomain)/\(streamCode))")
            current = level.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return parts.joined(separator: " <- ")
    }

    /// One line in the xcodebuild log, so CI output carries the raw codes per iOS version.
    static func report(_ test: XCTestCase, _ line: String) {
        let text = "MTLS_DIAG \(ProcessInfo.processInfo.operatingSystemVersionString) | \(line)"
        print(text)
        let attachment = XCTAttachment(string: text)
        attachment.lifetime = .keepAlways
        test.add(attachment)
    }
}
