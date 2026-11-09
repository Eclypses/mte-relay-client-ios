import SwiftUI

/// Host application for the conformance tests. It exists only to give them an app identity,
/// and therefore keychain access, which Relay needs to store its host record. Nothing here is
/// exercised — the tests drive the library directly.
@main
struct RelayConformanceHostApp: App {
    var body: some Scene {
        WindowGroup {
            Text("Relay conformance host")
                .padding()
        }
    }
}
