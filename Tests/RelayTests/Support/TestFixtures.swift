import Foundation
@testable import Relay

enum TestFixtures {
    static let endpoint = "https://relay.example.com"
    static let verificationRoute = "/api/mte-relay"
    static let pairingRoute = "/api/mte-pair"

    static let headerMetadata: [String: String] = [
        "Authorization": "Bearer test-token",
        "Content-Type": "application/json",
        "X-Trace-Id": "trace-1234"
    ]


    // MARK: Frame v2

    /// A 40-byte token: 16 client id, 8 issued-at, 16 MAC. Its text form is 54 characters.
    static let tokenText = "AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyAhIiMkJSYnKA"

    /// What auth answers with. Frame v2 requires both members: the relay object carries the
    /// sequence and time windows, which are pairing inputs, so a stub that omits it is
    /// testing a response the relay never sends.
    static let authResponseJSON = """
        {"clientId":"AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyAhIiMkJSYnKA","relay":{
          "discoverySchema":1,"buildVersion":"5.0.0","frameVersions":[2],"features":[],
          "mteProfile":"","kyberStrength":1024,"sequenceWindow":-63,"timeWindow":1000,
          "maxFrameBytes":65536,"maxMessageBytes":1048576,
          "maxMetadataBytes":{"MKE":61439,"MTE":61439},"transports":["http"]}}
        """

    static let emptyTextPayload = ""
    static let smallTextPayload = "hello relay"
    static let largeTextPayload = String(repeating: "relay-payload-", count: 2048)

    static let emptyBinaryPayload = Data()
    static let smallBinaryPayload = Data([0, 1, 2, 3, 4])
    static let largeBinaryPayload = Data(repeating: 0xAB, count: 256 * 1024)

    /// A generic error that is not a `RelayClientError`, so it exercises
    /// `RelayClientError.from(_:)`'s `.underlying` fallback. This was previously a bare `String`,
    /// which relied on a `String: Error` conformance the V5 lib no longer has.
    struct SyntheticError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // Errors of other types, converted via RelayClientError.from(_:)
    static let fixtureErrors: [Error] = [
        RelayClientError.networkFailure,
        SyntheticError(message: "synthetic failure")
    ]

    // current RelayClientError variants covering all associated-value cases
    static let relayClientErrors: [RelayClientError] = [
        .licenseCheckFailed,
        .invalidServerURL,
        .invalidRequestURL,
        .invalidURLComponents,
        .hostResolutionFailed,
        .requestPreparationFailed,
        .encodingFailed,
        .decodingFailed,
        .networkFailure,
        .invalidRelayResponse,
        .fileWriteFailed("/tmp/relay-test"),
        .operationCancelled,
        .operationTimedOut(10.0),
        .pairingFailed("fixture-reason"),
        .statePersistenceFailed("fixture-reason"),
        .logReadFailed,
        .underlying("fixture-raw-error"),
    ]
}
