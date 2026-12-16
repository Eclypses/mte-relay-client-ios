import XCTest
@testable import Relay

/// The path a request names, and the path the relay lives at, are two different things.
final class RelayPathTests: XCTestCase {

    private func route(_ url: String) -> String {
        RelayRequestBuilder().pathAndQuery(of: URLRequest(url: URL(string: url)!))
    }

    // MARK: The request's own path (section 8.1)

    /// The escaped path as sent. `URL.path` decoded `%2F`, so `/files/a%2Fb` -- one segment
    /// at the origin -- arrived as `/files/a/b`, two segments and a different resource.
    func testAnEncodedSlashStaysEncoded() {
        XCTAssertEqual("/files/a%2Fb", route("https://h.example/files/a%2Fb"))
    }

    /// `URL.path` also dropped a trailing slash, and `/users/` is not `/users` to every origin.
    func testATrailingSlashIsKept() {
        XCTAssertEqual("/users/", route("https://h.example/users/"))
    }

    func testTheQueryTravelsAsSent() {
        XCTAssertEqual("/echo?tag=a%2Bb&x=%20y", route("https://h.example/echo?tag=a%2Bb&x=%20y"))
    }

    func testAnEmptyPathIsTheRoot() {
        XCTAssertEqual("", route("https://h.example"))
    }

    // MARK: Where the relay is mounted

    /// One spelling per mount: the result keys the host, and two spellings of one prefix were
    /// two hosts pairing two pools against the same relay.
    func testEverySpellingOfAPrefixIsTheSameMount() {
        for prefix in ["relay", "/relay", "relay/", "/relay/", " /relay/ "] {
            XCTAssertEqual("/relay", RelayPathPrefix.normalized(prefix), prefix)
        }
    }

    func testNoPrefixIsTheRoot() {
        for prefix in [nil, "", "/", "  "] {
            XCTAssertEqual("", RelayPathPrefix.normalized(prefix), String(describing: prefix))
        }
    }

    func testAMultiSegmentPrefixKeepsItsInnerSlashes() {
        XCTAssertEqual("/edge/v1", RelayPathPrefix.normalized("/edge/v1/"))
    }
}
