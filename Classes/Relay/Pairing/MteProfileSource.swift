import CryptoKit
import Foundation
import Mte
import RelayWire

/// The MTE licence, initialised once for the process.
///
/// It used to be initialised only in `Relay`'s initialiser, which made a working codec a
/// property of one entry point rather than of the library. Anything that reached MTE
/// another way -- the control plane on its own, a test, a future transport -- got an
/// uninitialised library, and the only symptom was `probe=error` in a profile that matched
/// no relay. The message then blamed the relay's configuration for a missing licence.
///
/// Every path that touches MTE goes through here now, and it is idempotent: the binding's
/// own call is, and the lazy makes it once per process regardless.
enum MteLicense {

    private static let initialized: Bool = {
        MteBase.initLicense(Settings.licCompanyName, Settings.licCompanyKey)
    }()

    /// - Throws: a relay error when the licence is refused.
    static func require() throws {
        guard initialized else {
            throw "MTE License Check Failed".relayError
        }
    }
}

/// This client's MTE profile string, computed once.
///
/// The probe costs two codec operations, so it runs on first read and is kept. A library
/// that cannot run it yields `error`, which matches nothing -- the setup path treats that
/// as fatal and says so, rather than letting it surface later as a 490 profile_mismatch
/// nobody can explain.
enum MteProfileSource {

    /// The Kyber strength this client uses. Discovery carries the relay's and the two are
    /// compared before any pairing work, because a mismatch produces a secret neither side
    /// can decrypt and no error that says so.
    static let kyberStrength = 1024

    static let profile: MteProfile = {
        do {
            try MteLicense.require()
            return MteProfile.build(
                version: MteBase.getVersion(),
                tokBytes: MteBase.getDefaultTokBytes(),
                drbg: MteBase.getDrbgsName(MteBase.getDefaultDrbg()),
                cipher: MteBase.getCiphersName(MteBase.getDefaultCipher()),
                hash: MteBase.getHashesName(MteBase.getDefaultHash()),
                verifiers: MteBase.getVerifiersName(MteBase.getDefaultVerifiers()),
                kyberStrength: kyberStrength,
                probe: probeDigest()
            )
        } catch {
            // Every accessor above needs a licensed library, so one that did not load or
            // was never licensed lands here. Yielding an unmatchable profile instead of
            // propagating means the failure surfaces once, at the compatibility check,
            // saying the probe did not run; propagating would instead take out whatever
            // happened to touch this object first, several layers from the cause.
            return MteProfile("mte/unavailable;probe=\(MteProfile.probeError)")
        }
    }()

    /// Two MKE encodes over the inputs pinned in `vectors/probe.json`, hashed.
    ///
    /// Failures yield `error` rather than throwing, matching the Go, TypeScript and Kotlin
    /// implementations, so a library that is not licensed yet produces an unmatchable
    /// profile instead of taking the process down.
    private static func probeDigest() -> String {
        do {
            let encoder = try MteMkeEnc()
            // setEntropy takes its argument inout and may zeroize it, so it gets a copy
            // and the pinned constant survives for the next call.
            var entropy = MteProfile.probeEntropy
            encoder.setEntropy(&entropy)
            encoder.setNonce(MteProfile.probeNonce)
            guard encoder.instantiate(MteProfile.probePersonalization) == mte_status_success else {
                return MteProfile.probeError
            }

            var combined = [UInt8]()
            for _ in 0..<MteProfile.probeOperations {
                let result = encoder.encode(MteProfile.probePlaintext)
                guard result.status == mte_status_success else { return MteProfile.probeError }
                combined.append(contentsOf: result.encoded)
            }
            // The first 8 bytes of SHA-256, lowercase hex. CryptoKit rather than a hand
            // written digest: the browser client wrote its own only because crypto.subtle
            // is unavailable over plain HTTP, which is not a constraint here.
            let digest = SHA256.hash(data: Data(combined))
            return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        } catch {
            return MteProfile.probeError
        }
    }
}
