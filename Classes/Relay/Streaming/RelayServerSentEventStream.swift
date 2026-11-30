import Foundation
import RelayWire


class RelayServerSentEventStream: NSObject, URLSessionDelegate, URLSessionDataDelegate, URLSessionTaskDelegate {
    init(hostUrl: String,
         mteHelper: MteHelper,
         streamId: UUID,
         httpClient: RelayHTTPClient,
         tlsHandler: RelayTLSChallengeHandler? = nil) {
        self.httpClient = httpClient
        self.hostUrl = hostUrl
        self.mteHelper = mteHelper
        self.streamId = streamId
        self.tlsHandler = tlsHandler
    }

    deinit {
        logger.info("Destroying RelayServerSentEventStream class\n")
    }

    private let logger = PackageLogger.makeLogger(for: RelayServerSentEventStream.self)

    weak var resultDelegate: RelayServerSentEventResultDelegate?
    var hostUrl: String!
    var mteHelper: MteHelper!
    var appResponse: HTTPURLResponse!
    var responsePairId: String!
    var requestPairId: String!
    var streamId: UUID!

    /// Every relay session comes from here, so streaming shares the control plane's cookies.
    private let httpClient: RelayHTTPClient
    /// Answers this stream's TLS challenges and classifies its failure; nil without TLS options.
    private let tlsHandler: RelayTLSChallengeHandler?
    private var session: URLSession?
    private var didCleanup = false
    private var relayResponse: HTTPURLResponse?
    private var frameMetadataParsed = false
    /// Reads RESPONSE then DATA as bytes arrive. One reader for the whole stream.
    private var reader: RelayFrameReader?
    /// The relay's advertised frame bound, so an oversized frame is refused rather than
    /// buffered.
    var maxFrameBytes = 65536
    /// The URL the caller requested. The response it receives carries this one, as it would
    /// without the relay, rather than the relay's own address.
    var callerURL: URL?
    private var didNotifyOpen = false
    private var didDeliverDecryptedData = false

    func cancel() {
        session?.invalidateAndCancel()
        session = nil
    }

    func openStream(request: URLRequest, pairId: String) {
        requestPairId = pairId
        session = httpClient.makeStreamingSession(delegate: self, delegateQueue: nil)
        session?.dataTask(with: request).resume()
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let relayResponse = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            reportAndCleanup(response: nil, error: RelayClientError.invalidRelayResponse)
            return
        }

        if (200...299).contains(relayResponse.statusCode),
           let mimeType = response.mimeType,
           mimeType == "application/octet-stream" {
            self.relayResponse = relayResponse
            completionHandler(.allow)
        } else {
            // Every request rides this core, not just event streams, so this must not be
            // described as an SSE failure: a plain POST that the relay answers 400 was
            // reporting "Unexpected SSE relay response status", which sends the reader looking
            // at their event-stream setup for a problem that is not there.
            completionHandler(.cancel)
            reportAndCleanup(response: relayResponse,
                             error: RelayClientError.relayRejectedRequest(statusCode: relayResponse.statusCode))
        }
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        do {
            try consume(data.bytes)
        } catch {
            reportAndCleanup(response: appResponse, error: error)
        }
    }

    /// Client certificate and server trust challenges go to the TLS handler; default handling
    /// without one, as before this method existed.
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let tlsHandler else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        tlsHandler.handle(challenge, taskIdentifier: task.taskIdentifier, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            reportAndCleanup(response: appResponse, error: tlsHandler?.classify(error, task: task) ?? error)
            return
        }

        // A body that stops without END is truncated, whatever the HTTP layer thinks of it:
        // binding END into the ciphertext exists so a cut-off response cannot pass as a
        // complete one (sections 4 and 9). Every ordinary request rides this path, not only
        // event streams, so accepting it handed callers half a body as the whole.
        //
        // An event stream is no exception. A caller's cancel arrives as an error, not here,
        // and a relay that drains or fails mid-stream ends with END or an ERROR frame, never a
        // bare close. Only a dropped connection or something between the client and the relay
        // cutting the body ends here without END.
        do {
            guard let reader else {
                throw RelayProtocolError("""
                    the relay's response ended before its RESPONSE frame (eof_before_end)
                    """)
            }
            try reader.finish()
            reportAndCleanup(response: appResponse, error: nil)
        } catch {
            reportAndCleanup(response: appResponse, error: error)
        }
    }

    private func reportAndCleanup(response: URLResponse?, error: Error?) {
        guard !didCleanup else { return }
        didCleanup = true

        resultDelegate?.relayServerSentEventCompleted(response: response,
                                                      error: error,
                                                      streamId: streamId,
                                                      pairId: responsePairId ?? requestPairId,
                                                      didDeliverData: didDeliverDecryptedData)

        session?.finishTasksAndInvalidate()
        session = nil
        relayResponse = nil
        reader = nil
        frameMetadataParsed = false
        didDeliverDecryptedData = false
        appResponse = nil
        responsePairId = nil
        requestPairId = nil
        resultDelegate = nil
        mteHelper = nil
    }

    /// Feeds newly arrived bytes to the frame reader and emits whatever whole DATA frames
    /// completed.
    ///
    /// Each DATA frame is one whole codec operation, so there is no chunk-decrypt session
    /// to start and no trailing MAC block to collect -- both of which the previous
    /// generation needed because the body was one long encryption. For an event stream
    /// that also means a frame is delivered the moment it completes, rather than whenever
    /// the chunk boundaries happened to line up.
    private func consume(_ newBytes: [UInt8]) throws {
        let reader = try requireReader()
        reader.append(newBytes)

        if !frameMetadataParsed {
            guard let head = try reader.readResponse() else { return }
            try beginResponse(head)
        }

        while let event = try reader.next() {
            guard case .data(let bytes, let end) = event else { break }
            if !bytes.isEmpty {
                didDeliverDecryptedData = true
                resultDelegate?.relayServerSentEventData(Data(bytes), streamId: streamId)
            }
            if end { break }
        }
    }

    private func requireReader() throws -> RelayFrameReader {
        if let reader { return reader }
        guard let mteHelper, let requestPairId else {
            throw RelayClientError.invalidRelayResponse
        }
        let created = RelayFrameReader(
            decode: { encoded in try mteHelper.decode(pairId: requestPairId, encoded: encoded).decodedBytes },
            maxFrameBytes: maxFrameBytes
        )
        reader = created
        return created
    }

    private func beginResponse(_ head: RelayResponseHead) throws {
        guard let relayResponse, let responseUrl = callerURL ?? relayResponse.url else {
            throw RelayClientError.invalidRelayResponse
        }

        // The relay's own headers describe the hop, never the origin's response.
        var transportHeaders = relayResponse.allHeaderFields as? [String: String] ?? [:]
        transportHeaders = transportHeaders.filter {
            !$0.key.lowercased().hasPrefix("x-mte-relay-")
        }
        let frameHeaders = head.headers.mapValues { $0.joined(separator: ", ") }

        appResponse = HTTPURLResponse(
            url: responseUrl,
            statusCode: head.status,
            httpVersion: nil,
            headerFields: RelayHeaderPolicy.mergeResponseHeaders(transport: transportHeaders,
                                                                 frame: frameHeaders)
        )
        responsePairId = requestPairId
        frameMetadataParsed = true

        if !didNotifyOpen, let appResponse {
            didNotifyOpen = true
            resultDelegate?.relayServerSentEventOpened(response: appResponse, streamId: streamId)
        }
    }

}