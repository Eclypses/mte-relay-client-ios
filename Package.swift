// swift-tools-version: 5.7

import PackageDescription
import Foundation

// Relay Package Version: 5.4.0
// Mte Version: 4.2.1

// mte-client-ios dependency resolution:
//   - By default, resolve the published package from GitHub by version (SPM resolves
//     by tag, so `from:` matches `v4.2.1`). This is REQUIRED: SPM forbids a package
//     that is itself consumed by version (as this lib is, via the plugins' `from:`)
//     from depending on a *path* (unstable) package. So there is deliberately NO
//     filesystem sibling auto-detection here — that produced an illegal path dep and
//     broke transitive resolution for every version-pinned consumer (CI, TestFlight).
//   - Set MTE_CLIENT_IOS_PATH only when developing mte-client-ios itself locally
//     (i.e. when THIS package is the root, e.g. `swift build`), not for consumers.
let mteClientRemoteURL = "https://github.com/Eclypses/mte-client-ios.git"
let mteClientVersion = "4.2.1"

func mteClientLocalPath() -> String? {
    if let override = ProcessInfo.processInfo.environment["MTE_CLIENT_IOS_PATH"],
       !override.isEmpty {
        return override
    }
    return nil
}

let mteClientDependency: Package.Dependency = {
    if let path = mteClientLocalPath() {
        return .package(path: path)
    }
    return .package(url: mteClientRemoteURL, from: Version(stringLiteral: mteClientVersion))
}()

let package = Package(
    name: "Relay",
    platforms: [
        .iOS(.v16)
    ],
    // RelayWire is deliberately NOT a product. It is an internal target: Relay's public
    // API exposes none of its types, and a product would put all of them under semver.
    // Its types are `public` only because Relay uses them across a module boundary. When
    // SocketX adopts the codec, decide then how to ship it -- adding a product later is
    // not a breaking change; removing one is.
    products: [
        .library(
            name: "Relay",
            targets: ["Relay"]
        )
    ],
    dependencies: [
        mteClientDependency
    ],
    targets: [
        // The frame version 2 wire codec.
        //
        // A separate target on purpose. SocketX must adopt this same codec -- that is the
        // whole point of the unification on the server -- and the only way to keep it
        // adoptable is to make "depends on nothing relay-specific" a thing the compiler
        // enforces rather than a thing we remember. It links no MTE and no Relay: it is
        // bytes and JSON, so it builds and tests without a licence or a device.
        .target(
            name: "RelayWire",
            path: "Classes/RelayWire"
        ),
        .target(
            name: "Relay",
            dependencies: [
                "RelayWire",
                .product(name: "Mte", package: "mte-client-ios")
            ],
            path: "Classes/Relay"
        ),
        .testTarget(
            name: "RelayWireTests",
            dependencies: ["RelayWire"],
            path: "Tests/RelayWireTests",
            // The vendored spec vectors. section 0 of the spec: these fixtures ARE the
            // specification, so the tests read the files rather than restating them.
            resources: [.copy("spec-vectors")]
        ),
        .testTarget(
            name: "RelayTests",
            dependencies: ["Relay"],
            path: "Tests/RelayTests",
            // The test PKI for the in process mutual TLS server, written by
            // scripts/make_mtls_fixtures.sh.
            resources: [.copy("Fixtures/mtls")]
        )
    ]
)
