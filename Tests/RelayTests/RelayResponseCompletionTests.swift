import XCTest
@testable import Relay
@testable import RelayWire

/// A response is complete only after END. Section 4 binds END into the ciphertext so a body
/// cut short cannot pass as a whole one, and section 9 has the relay end every response with
/// END or an ERROR frame, never a bare close.
final class RelayResponseCompletionTests: XCTestCase {

    // MARK: Frames, with an identity codec

    private func responseFrame(status: Int = 200, end: Bool = false) -> [UInt8] {
        let metadata = Array(#"{"status":\#(status),"v":2}"#.utf8)
        let payload = ResponseFrame(status: status, metadata: metadata).bytes
        let flags: UInt8 = end ? Envelope.flagEnd : 0
        return Envelope(kind: .response, flags: flags, length: UInt32(payload.count)).bytes + payload
    }

    private func dataFrame(_ app: [UInt8], end: Bool) -> [UInt8] {
        let flags: UInt8 = end ? Envelope.flagEnd : 0
        let payload = DataPlaintext.build(flags: flags, app: app)
        return Envelope(kind: .data, flags: flags, length: UInt32(payload.count)).bytes + payload
    }

    private func reader() -> RelayFrameReader {
        RelayFrameReader(decode: { $0 }, maxFrameBytes: 65536)
    }

    /// Drains whatever whole DATA frames the reader holds.
    private func drain(_ reader: RelayFrameReader, into out: inout [UInt8]) throws {
        while let event = try reader.next() {
            guard case .data(let bytes, let end) = event else { break }
            out += bytes
            if end { break }
        }
    }

    func testABodyThatEndsWithEndIsComplete() throws {
        let reader = reader()
        reader.append(responseFrame() + dataFrame([1, 2, 3], end: true))

        XCTAssertNotNil(try reader.readResponse())
        var body = [UInt8]()
        try drain(reader, into: &body)

        XCTAssertEqual([1, 2, 3], body)
        XCTAssertNoThrow(try reader.finish())
    }

    func testABodyThatStopsWithoutEndIsTruncated() throws {
        let reader = reader()
        reader.append(responseFrame() + dataFrame([1, 2, 3], end: false))

        XCTAssertNotNil(try reader.readResponse())
        var body = [UInt8]()
        try drain(reader, into: &body)

        XCTAssertThrowsError(try reader.finish())
    }

    /// Frames arriving a few bytes at a time, many of them, come out whole and in order. The
    /// reader advances an index rather than shifting the array, and reclaims the consumed
    /// prefix as it goes; this pins that the bookkeeping loses nothing at the seams.
    func testManyFramesFedInFragmentsAreReadWholeAndInOrder() throws {
        var wire = responseFrame()
        var expected = [UInt8]()
        for i in 0..<500 {
            let chunk = [UInt8](repeating: UInt8(i % 251), count: 1 + i % 97)
            expected += chunk
            wire += dataFrame(chunk, end: i == 499)
        }

        let reader = reader()
        var body = [UInt8]()
        var sawHead = false
        var offset = 0
        while offset < wire.count {
            let next = min(offset + 7, wire.count)
            reader.append(Array(wire[offset..<next]))
            offset = next
            if !sawHead { sawHead = try reader.readResponse() != nil }
            if sawHead { try drain(reader, into: &body) }
        }

        XCTAssertEqual(expected, body)
        XCTAssertNoThrow(try reader.finish())
    }

    // MARK: The request path

    private final class RecordingResultDelegate: RelayServerSentEventResultDelegate {
        var completionError: Error?
        var completed = false
        func relayServerSentEventOpened(response: URLResponse, streamId: UUID) {}
        func relayServerSentEventData(_ data: Data, streamId: UUID) {}
        func relayServerSentEventCompleted(response: URLResponse?, error: Error?, streamId: UUID,
                                           pairId: String?, didDeliverData: Bool) {
            completed = true
            completionError = error
        }
    }

    /// Every ordinary iOS request rides this path, and it reported a clean finish for a body
    /// that stopped without END -- including one that stopped before the RESPONSE frame.
    func testARelayResponseThatClosesWithoutEndFailsTheRequest() async throws {
        _ = try await Relay(httpClient: NoopRelayHTTPClient())
        let stream = RelayServerSentEventStream(hostUrl: "https://relay.invalid",
                                                mteHelper: MteHelper(),
                                                streamId: UUID(),
                                                httpClient: NoopRelayHTTPClient())
        let delegate = RecordingResultDelegate()
        stream.resultDelegate = delegate
        stream.openStream(request: URLRequest(url: URL(string: "https://relay.invalid/")!),
                          pairId: PairId.random().text)
        stream.cancel()

        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: URL(string: "https://relay.invalid/")!)
        let response = HTTPURLResponse(url: URL(string: "https://relay.invalid/")!,
                                       statusCode: 200,
                                       httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/octet-stream"])!
        stream.urlSession(session, dataTask: task, didReceive: response) { _ in }
        stream.urlSession(session, task: task, didCompleteWithError: nil)

        XCTAssertTrue(delegate.completed)
        XCTAssertNotNil(delegate.completionError, "a response with no END is not a complete one")
    }
}
