import Foundation

public struct RelayHostSettings: Sendable, Equatable {
    public static let defaultMinPairs = 5
    public static let defaultBasePairs = 8
    public static let defaultMaxPairs = 15
    public static let defaultAcquisitionWaitTime: TimeInterval = 1.0
    public static let defaultKeepAliveInterval: TimeInterval = 300.0

    public var minPairs: Int
    public var basePairs: Int
    public var maxPairs: Int
    public var keepAliveInterval: TimeInterval
    public var acquisitionWaitTime: TimeInterval

    public init(minPairs: Int = RelayHostSettings.defaultMinPairs,
                basePairs: Int = RelayHostSettings.defaultBasePairs,
                maxPairs: Int = RelayHostSettings.defaultMaxPairs,
                keepAliveInterval: TimeInterval = RelayHostSettings.defaultKeepAliveInterval,
                acquisitionWaitTime: TimeInterval = RelayHostSettings.defaultAcquisitionWaitTime) {
        self.minPairs = minPairs
        self.basePairs = basePairs
        self.maxPairs = maxPairs
        self.keepAliveInterval = keepAliveInterval
        self.acquisitionWaitTime = acquisitionWaitTime
    }
}

actor RelayHostSettingsStore {
    private let defaultSettings = RelayHostSettings()
    private var settingsByHost: [String: RelayHostSettings] = [:]

    func settings(for host: String) -> RelayHostSettings {
        settingsByHost[host] ?? defaultSettings
    }

    func updateSettings(_ settings: RelayHostSettings, for host: String) {
        settingsByHost[host] = settings
    }

    /// Whether the caller set settings for this host, as opposed to it running on defaults.
    ///
    /// Discovery adopts a server-derived keep-alive interval only where the caller expressed
    /// no preference, so the two have to be told apart. This store never inserts on read,
    /// which is what makes the distinction available at all.
    func isConfiguredByCaller(for host: String) -> Bool {
        settingsByHost[host] != nil
    }
}