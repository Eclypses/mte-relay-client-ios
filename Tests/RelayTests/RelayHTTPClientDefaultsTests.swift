import XCTest
@testable import Relay

final class RelayHTTPClientDefaultsTests: XCTestCase {

    /// A relay host that does not resolve must fail the request, as it does on Android and
    /// with the caller's own `URLSession.shared` request. Waiting for connectivity turned a
    /// typo in the host into a request that hung, with no error, for the resource timeout.
    func testTheDefaultDoesNotWaitForConnectivity() {
        XCTAssertFalse(URLSessionRelayHTTPClient.relayDefault().waitsForConnectivity)
    }

    /// A quiet event stream lives as long as the relay keeps it open. `.ephemeral`'s 60 s
    /// ended it at a minute, under the relay's own 90 s idle limit.
    func testTheDefaultOutwaitsTheRelaysIdleLimit() {
        XCTAssertEqual(300, URLSessionRelayHTTPClient.relayDefault().timeoutIntervalForRequest)
    }

    /// Its own cookie store, so relay cookies neither persist nor mix with the app's.
    func testTheDefaultIsEphemeral() {
        XCTAssertNotIdentical(HTTPCookieStorage.shared,
                              URLSessionRelayHTTPClient.relayDefault().httpCookieStorage)
    }
}
