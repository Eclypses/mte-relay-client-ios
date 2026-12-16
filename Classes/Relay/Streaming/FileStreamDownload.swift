// The MIT License (MIT)
//
// Copyright (c) Eclypses, Inc.
//
// All rights reserved.
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.


import Foundation
import RelayWire

class FileStreamDownload: NSObject, URLSessionDelegate, URLSessionDataDelegate, URLSessionTaskDelegate {
    
    // MARK: init
    init(hostUrl: String,
         mteHelper: MteHelper,
         downloadId: UUID,
         httpClient: RelayHTTPClient,
         tlsHandler: RelayTLSChallengeHandler? = nil) {
        self.httpClient = httpClient
        self.downloadId = downloadId
        self.hostUrl = hostUrl
        self.mteHelper = mteHelper
        self.tlsHandler = tlsHandler
    }
    
    deinit {
        logger.info("Destroying RelayFileStreamDownload class\n")
    }
    
    // MARK: Class variables
    /// Every relay session comes from here, so streaming shares the control plane's cookies.
    private let httpClient: RelayHTTPClient
    /// Answers this download's TLS challenges and classifies its failure; nil without TLS options.
    private let tlsHandler: RelayTLSChallengeHandler?
    private let logger = PackageLogger.makeLogger(for: FileStreamDownload.self)
    weak var fileDownloadResultDelegate: FileDownloadResultDelegate?
    weak var relayStreamCompletionDelegate: RelayStreamCompletionDelegate?
    var hostUrl: String!
    var mteHelper: MteHelper!
    var downloadedFilename: String = ""
    var newFileHandle: FileHandle!
    var storedFileUrl: URL!
    var appResponse: HTTPURLResponse!
    var responsePairId: String!
    var requestPairId: String!
    var downloadedBytesSoFar: Int = 0
    var contentLength = Double(0)
    var downloadId: UUID!
    
    var startTime: Date!
    var endTime: Date!

    
    private var session: URLSession?
    private var didCleanup = false
    private var relayResponse: HTTPURLResponse?
    private var frameMetadataParsed = false
    /// Reads RESPONSE then DATA as bytes arrive. One reader for the whole download.
    private var reader: RelayFrameReader?
    /// The relay's advertised frame bound, so an oversized frame is refused rather than
    /// buffered.
    var maxFrameBytes = 65536
    /// The URL the caller requested, which the response it receives carries.
    var callerURL: URL?
    
    // MARK: Public functions
    func cancel() {
        session?.invalidateAndCancel()
        session = nil
    }
    
    func downloadStream(request: URLRequest, downloadUrl: URL, pairId: String) {
        self.requestPairId = pairId
        self.storedFileUrl = downloadUrl
        self.downloadedFilename = storedFileUrl.lastPathComponent
        do {
            newFileHandle = try FileHandle(forWritingTo: storedFileUrl)
            
            session = httpClient.makeStreamingSession(delegate: self, delegateQueue: nil)
            session?.dataTask(with: request).resume()
        } catch {
            reportAndCleanup(response: nil, error: "Unable to create fileHandle for downloaded file. Error: \(error.localizedDescription)".relayError)
        }
    }
    
    
    // MARK: delegate methods
    
    // Called when download starts to confirm mime type and response code
    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        startTime = Date()
        Task {
            guard let relayResponse = response as? HTTPURLResponse else {
                reportAndCleanup(response: nil, error: "Unable to retrieve download response.".relayError)
                return
            }
            if (200...299).contains(relayResponse.statusCode),
               let mimeType = response.mimeType,
               mimeType == "application/octet-stream" {
                // No total from the hop: a framed response never declares Content-Length
                // (section 9), and the origin's own is stripped from the frame (section 8.2).
                // Progress reports bytes so far against a total of 0, meaning unknown.
                self.relayResponse = relayResponse
                completionHandler(.allow)
            } else {
                // The same error the request path reports. As a bare string it read as "the
                // pair may be corrupt", so a proxy's 413 -- which never reached a decoder --
                // cost the pair. A refusal the relay sent is told apart by its header.
                completionHandler(.cancel)
                reportAndCleanup(response: relayResponse,
                                 error: RelayClientError.relayRejectedRequest(statusCode: relayResponse.statusCode))
                return
            }
        }
    }
    
    // Called periodically throughout download stream
    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        do {
            try consume(data.bytes)
        } catch {
            reportAndCleanup(response: nil, error: "Unable to download \(downloadedFilename). Error: \(error.localizedDescription)".relayError)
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

    // Called when download is complete
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error {
            // A TLS kind reaches the caller as itself, not folded into the download's message.
            if let tlsError = tlsHandler?.classify(error, task: task) as? RelayClientError, tlsError.isTLSKind {
                reportAndCleanup(response: nil, error: tlsError)
                return
            }
            reportAndCleanup(response: nil, error: "Download \(downloadedFilename) response error. Error: \(error.localizedDescription)".relayError)
        } else {
            do {
                guard frameMetadataParsed,
                      let newFileHandle,
                      let appResponse else {
                    throw RelayClientError.invalidRelayResponse
                }

                // A clean end of stream is only clean after END. EOF before it is 477
                // eof_before_end: the body is truncated, and handing a partial file to the
                // caller as complete is the failure this refuses.
                try reader?.finish()
                self.relayStreamCompletionDelegate = nil

                try newFileHandle.close()

                let ending = Date()
                let duration = ending.timeIntervalSince(self.startTime)
                logger.info("\(self.downloadedFilename) of \(self.downloadedBytesSoFar) bytes has been has been downloaded and decrypted successfully in \(String(format: "%.3f", duration * 1000)) milliseconds!")

                reportAndCleanup(response: appResponse, error: nil)
            } catch {
                reportAndCleanup(response: nil, error: "Unable to finishDecrypt. Error: \(error.localizedDescription)".relayError)
            }
        }
        
    }
    
    func reportAndCleanup(response: URLResponse?, error: Error?) {
        guard !didCleanup else { return }
        didCleanup = true
        
        if error != nil {
            logger.error("\(error?.localizedDescription ?? "Unknown error")")
            if let fileHandle = try? FileHandle(forWritingTo: storedFileUrl) {
                try? fileHandle.truncate(atOffset: 0)
                try? fileHandle.close()
            }
        }
        
        fileDownloadResultDelegate?.fileDownloadResult(storedFileUrl: storedFileUrl,
                                                       response: response,
                                                       error: error,
                                                       downloadId: downloadId,
                                                       pairId: responsePairId ?? requestPairId)

        session?.finishTasksAndInvalidate()
        session = nil
        
        try? newFileHandle?.close()
        newFileHandle = nil
        relayResponse = nil
        reader = nil
        frameMetadataParsed = false
        storedFileUrl = nil
        appResponse = nil
        responsePairId = nil
        requestPairId = nil
        relayStreamCompletionDelegate = nil
        fileDownloadResultDelegate = nil
        mteHelper = nil
    }

    /// Feeds newly arrived bytes to the frame reader and writes whatever whole DATA
    /// frames completed straight to disk.
    ///
    /// Each DATA frame is one whole codec operation, so there is no chunk-decrypt session
    /// to start and no trailing MAC block to collect at the end -- both of which the
    /// previous generation needed because the body was one long encryption.
    private func consume(_ newBytes: [UInt8]) throws {
        let reader = try requireReader()
        reader.append(newBytes)

        if !frameMetadataParsed {
            guard let head = try reader.readResponse() else { return }
            try beginResponse(head)
        }

        while let event = try reader.next() {
            guard case .data(let bytes, let end) = event else { break }
            if !bytes.isEmpty { try write(bytes) }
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

        // The same merge the request path uses. Merging the hop's headers raw let its
        // Content-Type (always octet-stream) and Content-Length (the frame's) describe the
        // caller's file whenever the origin sent none.
        let transportHeaders = relayResponse.allHeaderFields as? [String: String] ?? [:]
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
    }

    private func write(_ bytes: [UInt8]) throws {
        downloadedBytesSoFar += bytes.count
        relayStreamCompletionDelegate?.streamCompletionPercentage(from: hostUrl,
                                                                  bytesCompleted: Double(downloadedBytesSoFar),
                                                                  totalBytes: contentLength)
        try newFileHandle.write(contentsOf: bytes)
    }

    
}
