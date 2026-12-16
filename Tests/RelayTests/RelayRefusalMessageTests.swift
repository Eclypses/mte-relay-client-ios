import XCTest
@testable import Relay
@testable import RelayWire

/// What a control-plane refusal says it was.
///
/// Auth and pairing are plain JSON over HTTP, not framed, so a refusal there arrives as an
/// HTTP status plus `X-MTE-Relay-Error: <code> <reason>` -- and the reason is the half that
/// decides what to do. 490 `pair_limit` and 490 `profile_mismatch` are the same status and
/// nothing like the same problem.
///
/// This used to report the response body alone. On the control plane that body is often empty
/// or an ERROR frame, so a live 490 surfaced as "No Response Message from the Server": a
/// message that says nothing and points nowhere. It cost most of a session to find that the
/// relay had been saying `pair_limit` the whole time.
final class RelayRefusalMessageTests: XCTestCase {

    /// Answers every request with one prepared refusal.
    private struct RefusingHTTPClient: RelayHTTPClient {
        var status: Int
        var headers: [String: String]
        var body: Data

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let response = HTTPURLResponse(url: request.url!,
                                           statusCode: status,
                                           httpVersion: nil,
                                           headerFields: headers)!
            return (body, response)
        }

        func makeStreamingSession(delegate: URLSessionDelegate,
                                  delegateQueue: OperationQueue?) -> URLSession {
            URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: delegateQueue)
        }
    }

    /// The message a refusal produces, by authenticating against a relay that refuses.
    private func message(status: Int, headers: [String: String], body: Data) async -> String {
        let client = RefusingHTTPClient(status: status, headers: headers, body: body)
        do {
            _ = try await PairingHelper.verifyRelayServer(hostUrl: "https://relay.invalid",
                                                           currentClientId: "",
                                                           httpClient: client)
            return "<no error thrown>"
        } catch {
            return "\(error)"
        }
    }

    /// The case that motivated this: a real 490 whose body carried nothing readable.
    func testTheReasonIsNamedWhenTheBodyIsEmpty() async {
        let text = await message(status: 490,
                                 headers: [RelayWire.RelayError.header: "490 pair_limit"],
                                 body: Data())

        XCTAssertTrue(text.contains("pair_limit"), text)
        XCTAssertTrue(text.contains("490"), text)
        XCTAssertFalse(text.contains("No Response Message"), text)
    }

    /// An ERROR frame body is bytes, not prose. Decoding it as UTF-8 yields noise, so the
    /// header is what gets reported.
    func testAnErrorFrameBodyDoesNotBecomeTheMessage() async {
        // 12-byte frame v2 envelope: magic, version 2, kind 3 (ERROR), flags END.
        let frame = Data([0x89, 0x4D, 0x54, 0x02, 0x03, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        let text = await message(status: 477,
                                 headers: [RelayWire.RelayError.header: "477 eof_before_end"],
                                 body: frame)

        XCTAssertTrue(text.contains("eof_before_end"), text)
    }

    /// Both carriers present: the reason leads, and the relay's own prose is kept.
    func testAReadableBodyIsKeptAlongsideTheReason() async {
        let text = await message(status: 478,
                                 headers: [RelayWire.RelayError.header: "478 frame_version_unsupported"],
                                 body: Data(#"{"message":"this server accepts [2]"}"#.utf8))

        XCTAssertTrue(text.contains("frame_version_unsupported"), text)
        XCTAssertTrue(text.contains("this server accepts [2]"), text)
    }

    /// A refusal from something that is not a relay -- a proxy, a load balancer -- has no
    /// header to read. The body is all there is, and it is still better than a placeholder.
    func testABodyAloneIsUsedWhenNoHeaderIsPresent() async {
        let text = await message(status: 502,
                                 headers: [:],
                                 body: Data("upstream connect error".utf8))

        XCTAssertTrue(text.contains("upstream connect error"), text)
    }

    /// Nothing to go on at all: say so, and name the status rather than inventing a cause.
    func testAnEmptyRefusalSaysSoAndNamesTheStatus() async {
        let text = await message(status: 503, headers: [:], body: Data())

        XCTAssertTrue(text.contains("503"), text)
        XCTAssertFalse(text.contains("No Response Message"), text)
    }
}
