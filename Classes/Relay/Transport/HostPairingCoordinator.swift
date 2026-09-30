import Foundation
import RelayWire

struct HostPairingCoordinator {
    func setUpPairs(httpClient: RelayHTTPClient,
                    hostUrl: String,
                    hostUrlB64: String,
                    settings: RelayHostSettings,
                    currentToken: Token?,
                    mteHelper: MteHelper,
                    updateToken: @escaping @Sendable (Token) async -> Void,
                    applyDiscovery: @escaping @Sendable (Discovery) async throws -> Void,
                    persistHostSession: @escaping @Sendable () -> Void) async throws -> HostStorageHelper {
        let storageHelper = try await HostStorageHelper(hostB64: hostUrlB64)

        // A token from a previous run is presented so the relay can refresh it and keep
        // this client's id, rather than issuing a new one and orphaning whatever pairs the
        // relay still holds.
        let startingClientId = currentToken?.text ?? storageHelper.storedHost?.clientId ?? ""

        // Discovery is adopted between auth and pair, inside this call. It cannot be done
        // afterwards: both pairing windows come from it and the pairs are built with them.
        let auth = try await PairingHelper.initialPairingWithHost(hostUrl: hostUrl,
                                                                   pairCount: settings.basePairs,
                                                                   currentClientId: startingClientId,
                                                                   mteHelper: mteHelper,
                                                                   httpClient: httpClient,
                                                                   adoptDiscovery: applyDiscovery)
        await updateToken(auth.token)
        persistHostSession()

        return storageHelper
    }

    func repairPairs(storageHelper: HostStorageHelper?,
                     setUpPairs: @escaping @Sendable () async throws -> HostStorageHelper) async throws -> HostStorageHelper {
        return try await setUpPairs()
    }
}
