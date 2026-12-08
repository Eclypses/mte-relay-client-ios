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

// MARK: EncryptorActor
actor EncryptorActor {
    private unowned let parent: FileStreamUpload
    private var isEncrypting = false
    private var pendingSignal = false

    init(parent: FileStreamUpload) {
        self.parent = parent
    }

    func signalEncryptChunk() async {
        if isEncrypting {
            pendingSignal = true
            return
        }
        isEncrypting = true
        await performEncryptChunk()
    }

    private func performEncryptChunk() async {
        do {
            try await parent.encryptChunk()
        } catch {
            parent.reportAndCleanup(data: nil,
                                    response: nil,
                                    error: "File upload failed. Error: \(error.localizedDescription)".relayError)
        }

        if pendingSignal {
            pendingSignal = false
            await performEncryptChunk()
        } else {
            isEncrypting = false
        }
    }
}

class FileStreamUpload: NSObject, URLSessionDelegate, StreamDelegate, URLSessionStreamDelegate, URLSessionDataDelegate {
    
    // MARK: init
    init(hostUrl: String,
         mteHelper: MteHelper,
         uploadId: UUID,
         httpClient: RelayHTTPClient,
         tlsHandler: RelayTLSChallengeHandler? = nil) {
        self.httpClient = httpClient
        self.uploadId = uploadId
        self.hostUrl = hostUrl
        self.mteHelper = mteHelper
        self.tlsHandler = tlsHandler
    }
    
    deinit {
        logger.info("Destroying FileStreamUpload class\n")
        
    }
    
    // MARK: Class variables
    /// Every relay session comes from here, so streaming shares the control plane's cookies.
    private let httpClient: RelayHTTPClient
    /// Answers this upload's TLS challenges and classifies its failure; nil without TLS options.
    private let tlsHandler: RelayTLSChallengeHandler?
    private let logger = PackageLogger.makeLogger(for: FileStreamUpload.self)
    weak var relayStreamCompletionDelegate: RelayStreamCompletionDelegate?
    weak var relayStreamDelegate: RelayStreamDelegate?
    weak var fileUploadResultDelegate: FileUploadResultDelegate?
    weak var mteHelper: MteHelper!
    var hostUrl: String!
    var pairId: String!
    var originalContentLength = 0
    var relayContentLength = 0
    var encryptedByteCount = 0
    var fileBuffer = [UInt8](repeating: 0, count: Settings.streamBufferSize)
    var uploadState: UploadState = .notStarted
    var uploadId: UUID!
    /// The binary frame preamble (header + encoded metadata) written to the
    /// network stream before the first encrypted body chunk.
    private var requestFrame: [UInt8] = []
    /// Assembles each body chunk into a DATA frame. Bound to this upload's pair.
    private var writer: RelayFrameWriter?
    /// The URL the caller requested, which the response it receives carries.
    private var callerURL: URL?
    /// Held back one chunk so the last DATA can carry END without the length being known
    /// in advance.
    private var pendingChunk: [UInt8]?
    
    private var session: URLSession?
    private lazy var encryptorActor = EncryptorActor(parent: self)
    private var responseBuffer = Data()
    
    var startTime: Date!
    var endTime: Date!
    
    enum UploadState {
        case notStarted
        case getFileStarted
        case allBytesUploading
        case encryptInProgress
        case encryptFinished
        case uploadInProgress
        case uploadComplete
    }
    
    // MARK: Bound Streams
    struct FileBoundStreams {
        var input: InputStream
        var output: OutputStream
    }
    
    // Single lazy property to initialize bound streams and proxy
    private lazy var fileBoundStreams: FileBoundStreams = {
        var inputOrNil: InputStream? = nil
        var outputOrNil: OutputStream? = nil
        
        // Set up bound streams
        Stream.getBoundStreams(withBufferSize: Settings.streamBufferSize,
                               inputStream: &inputOrNil,
                               outputStream: &outputOrNil)
        guard let input = inputOrNil, let output = outputOrNil else {
            fatalError("Failed to create bound streams.")
        }
        
        // Create proxy delegate to avoid retain cycle
        proxy = StreamDelegateProxy(target: self)
        
        // Configure output stream with the proxy
        output.delegate = proxy
        output.schedule(in: .current, forMode: .default)
        output.open()
        
        input.delegate = proxy
        input.schedule(in: .main, forMode: .default)
        input.open()
        
        return FileBoundStreams(input: input, output: output)
    }()
    
    private var proxy: StreamDelegateProxy?  // Retain proxy for later cleanup
    
    private func cleanupFileBoundStreams() {
        
        // Ensure fileBoundStreams are initialized
        let streams = fileBoundStreams
        
        // Close and remove streams
        streams.input.close()
        streams.input.remove(from: .current, forMode: .default)
        
        streams.output.close()
        streams.output.remove(from: .main, forMode: .default)
        
        // Release references to allow deinitialization
        proxy = nil  // Break retain cycle by clearing proxy reference
    }
    
    
    struct NetworkBoundStreams {
        let input: InputStream
        let output: OutputStream
    }
    
    lazy var networkBoundStreams: NetworkBoundStreams = {
        var inputOrNil: InputStream? = nil
        var outputOrNil: OutputStream? = nil
        Stream.getBoundStreams(withBufferSize: Settings.streamBufferSize,
                               inputStream: &inputOrNil,
                               outputStream: &outputOrNil)
        guard let input = inputOrNil, let output = outputOrNil else {
            fatalError("On return of `getBoundStreams`, both `inputStream` and `outputStream` will contain non-nil streams.")
        }
        // configure and open output stream
        output.delegate = self
        output.schedule(in: .current, forMode: .default)
        output.open()
        return NetworkBoundStreams(input: input, output: output)
    }()
    
    private func cleanupNetworkBoundStreams() {
        
        // Ensure networkBoundStreams are initialized
        let streams = networkBoundStreams
        
        // Close and remove streams
        streams.input.close()
        streams.input.remove(from: .current, forMode: .default)
        
        streams.output.close()
        streams.output.remove(from: .current, forMode: .default)
        
    }
    
    // MARK: Public Functions
    func cancel() {
        session?.invalidateAndCancel()
        session = nil
    }

    /// Starts a true chunked-streaming upload using the binary frame protocol.
    ///
    /// The `plan` is produced by `RelayRequestBuilder.prepareStreamingRequest`
    /// and contains the pre-built frame preamble and the pairId that was
    /// acquired when the request metadata was encoded.  This method:
    ///  1. Initialises MKE streaming encrypt on the already-acquired pair.
    ///  2. Writes the binary frame preamble into the network pipe so it
    ///     arrives at the server before any encrypted body bytes.
    ///  3. Kicks off the URLSession streamed upload task.
    ///  4. Signals the app delegate to start writing file bytes.
    func uploadStream(plan: RelayStreamingPlan) async throws {
        self.pairId        = plan.pairId.text
        self.requestFrame  = plan.requestFrame
        self.writer        = plan.writer
        self.callerURL     = plan.callerURL
        originalContentLength = plan.originalContentLength

        guard originalContentLength > 0 else {
            let msg = "uploadStream requires a positive Content-Length in the request"
            logger.error("\(msg)")
            throw msg.relayError
        }

        // Chunked, not length-declared. Frame v2 splits the body into DATA frames, each
        // one an encode with its own overhead, so the total is not known before the last
        // one is built. There is no MKE chunk session any more either: each DATA frame is
        // one whole Encode, so nothing has to be driven in pieces and there is no trailing
        // MAC length to predict.
        relayContentLength = -1

        // Force the lazy networkBoundStreams initialiser to run (opens streams, registers
        // the delegate) then synchronously write the REQUEST frame into the pipe buffer.
        // It is small, so it fits within the bound-stream buffer without blocking.
        _ = writeToOutputStream(outputStream: networkBoundStreams.output,
                                buffer: Data(requestFrame))

        var relayRequest = URLRequest(url: plan.proxyURL)
        relayRequest.httpMethod = RelayMethod.POST
        relayRequest.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        // No Content-Length: URLSession uses chunked transfer encoding without one, which
        // is what a DATA-framed body needs.
        relayRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        RelayHeaderPolicy.applyPlaintext(plan.plaintextHeaders, to: &relayRequest)
        relayRequest.setValue(plan.routeValue, forHTTPHeaderField: Discovery.routeHeader)

        uploadState = .encryptInProgress
        startTime   = Date()

        session = httpClient.makeStreamingSession(delegate: self, delegateQueue: .main)
        session?.uploadTask(withStreamedRequest: relayRequest).resume()
        getFileStream()
    }
    
    // MARK: Stream Delegate Methods
    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {

        switch eventCode {
        case .hasBytesAvailable, .hasSpaceAvailable:
            Task {
                await encryptorActor.signalEncryptChunk()
            }
        case .errorOccurred:
            logger.error("Error occurred. Closing Streams")
            reportAndCleanup(data: nil,
                             response: nil,
                             error: "File upload failed. NetworkBoundStream returned error.".relayError)
        default:
            return
        }

    }
    
    /// Reads one chunk of the caller's body and sends the *previous* one as a DATA frame.
    ///
    /// One chunk is held back so the last frame can carry END without the total length
    /// being known in advance. A body that ends without END is 477 eof_before_end, which
    /// poisons the pair on the relay's side.
    func encryptChunk() async throws {
        guard uploadState == .encryptInProgress, let writer else { return }
        guard fileBoundStreams.input.hasBytesAvailable else { return }

        // Bounded by the relay's own frame size, so a chunk can never build a frame it
        // would refuse with 481 frame_too_large.
        // The relay's own frame bound decides this. A larger read would build a frame it
        // refuses with 481 frame_too_large; a smaller one would only spend more operations.
        let limit = min(Settings.streamBufferSize, writer.maxChunkBytes)
        let bytesRead = fileBoundStreams.input.read(&fileBuffer, maxLength: limit)
        guard bytesRead > 0 else { return }

        if let previous = pendingChunk {
            try await sendData(previous, end: false)
        }
        pendingChunk = Array(fileBuffer.prefix(bytesRead))
        encryptedByteCount += bytesRead

        if allBytesEncrypted() {
            try await finishEncrypt()
        }
    }

    private func sendData(_ app: [UInt8], end: Bool) async throws {
        guard let writer else { return }
        let (plaintext, flags) = writer.dataPlaintext(app, end: end)
        // One codec operation per DATA frame, counted identically by the relay's decoder.
        let encoded = try await mteHelper.encode(pairId: pairId, bytes: plaintext)
        let frame = try writer.dataFrame(encoded: encoded.encodedBytes, flags: flags)
        _ = writeToOutputStream(outputStream: networkBoundStreams.output, buffer: Data(frame))
    }

    func finishEncrypt() async throws {
        if networkBoundStreams.output.hasSpaceAvailable {
            uploadState = .encryptFinished
            // The last frame carries END. A body that turns out to be empty still sends
            // one DATA whose plaintext is the flags byte alone, because a length 0 frame
            // performs no operation and so binds no END at all.
            try await sendData(pendingChunk ?? [], end: true)
            pendingChunk = nil
            uploadState = .uploadComplete

            let ending = Date()
            let duration = ending.timeIntervalSince(self.startTime)
            logger.info("Finished reading and encrypting \(self.encryptedByteCount) bytes in \(String(format: "%.3f", duration * 1000)) milliseconds")

            self.networkBoundStreams.output.close()
        }
    }
    
    func allBytesEncrypted() -> Bool {
        self.relayStreamCompletionDelegate?.streamCompletionPercentage(from: hostUrl, bytesCompleted: Double(encryptedByteCount),
                                                                       totalBytes: Double(originalContentLength))
        if encryptedByteCount == originalContentLength {
            cleanupFileBoundStreams()
            return true
        }
        return false
    }
    
    func writeToOutputStream(outputStream: OutputStream, buffer: Data) -> Int {
        var bytesLeft = buffer.count
        var totalBytesWritten = 0
        
        while bytesLeft > 0 {
            // Calculate the range of data to write
            let range = totalBytesWritten..<totalBytesWritten + bytesLeft
            let chunk = buffer.subdata(in: range)
            
            // Write data to the output stream
            let bytesWritten = chunk.withUnsafeBytes { outputStream.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: bytesLeft) }
            
            // Check for errors
            if bytesWritten < 0 {
                if let streamError = outputStream.streamError {
                    reportAndCleanup(data: nil,
                                     response: nil,
                                     error: "writeToOutputStream failed. Error: \(streamError.localizedDescription)".relayError)
                }
                break
            }
            
            // Update counters
            totalBytesWritten += bytesWritten
            bytesLeft -= bytesWritten
        }
        return totalBytesWritten
    }
    
    // Attach networkBoundStream.input to URLSession.dataTask
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    needNewBodyStream completionHandler: @escaping (InputStream?) -> Void) {
        completionHandler(networkBoundStreams.input)
    }
    
    // Per-chunk upload progress: trace only. This fires for every chunk, so it
    // must never log at info — the aggregate is logged once on completion below.
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        logger.trace("Bytes sent: \(bytesSent), total: \(totalBytesSent)/\(totalBytesExpectedToSend)")
    }
    
    // Called when upload is complete to get the http response
    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        Task {
            // Access the HTTP response
            if let relayResponse = response as? HTTPURLResponse {
                logger.info("Upload of \(self.relayContentLength) bytes completed.")
                logger.info("FileUpload Response Code: \(relayResponse.statusCode)")
                completionHandler(.allow)
            }
        }
    }
    
    
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        responseBuffer.append(data)
        logger.info("Received response of: \(data.count) bytes")
        endTime = Date()
        let duration = endTime.timeIntervalSince(startTime)
        logger.info("File upload and response received in \(String(format: "%.3f", duration * 1000)) milliseconds")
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
            reportAndCleanup(data: nil, response: task.response, error: tlsHandler?.classify(error, task: task) ?? error)
            return
        }

        guard let relayResponse = task.response as? HTTPURLResponse else {
            reportAndCleanup(data: nil,
                             response: task.response,
                             error: RelayClientError.invalidRelayResponse)
            return
        }

        if 200...226 ~= relayResponse.statusCode {
            processResponse(relayResponse, responseBuffer)
        } else {
            reportAndCleanup(data: nil,
                             response: relayResponse,
                             error: String(relayResponse.statusCode).relayError)
        }
    }
    
    //MARK: Private functions
    private func getFileStream() {
        DispatchQueue.global().async {
            self.fileBoundStreams.input.open()
            self.relayStreamDelegate?.getRequestBodyStream(outputStream: self.fileBoundStreams.output)
        }
    }
    
    fileprivate func processResponse(_ relayResponse: HTTPURLResponse, _ data: Data) {
        do {
            // The relay server now returns a binary frame for every response.
            // RelayResponseDecoder handles frame parsing, header decryption,
            // and body decryption in one step — the same path as dataTask.
            let responseDecoder = RelayResponseDecoder()
            let (decodedData, appResponse) = try responseDecoder.decode(
                relayResponse: relayResponse,
                relayPayload: data,
                responseURL: callerURL ?? relayResponse.url!,
                requestPairId: pairId,
                maxFrameBytes: writer?.maxFrameBytes ?? 65536,
                mteHelper: mteHelper
            )
            reportAndCleanup(data: decodedData, response: appResponse, error: nil)
        } catch {
            reportAndCleanup(data: nil, response: nil, error: error)
        }
    }
    
    private var didCleanup = false
    func reportAndCleanup(data: Data?, response: URLResponse?, error: Error?) {
        if error != nil {
            logger.error("\(error?.localizedDescription ?? "Unknown error")")
        }
        guard !didCleanup else { return }
        didCleanup = true

        fileUploadResultDelegate?.fileUploadResult(data: data,
                                                   response: response,
                                                   error: error,
                                                   uploadId: uploadId,
                                                   pairId: pairId)
        session?.finishTasksAndInvalidate()
        session = nil
        cleanupFileBoundStreams()
        cleanupNetworkBoundStreams()
        relayStreamDelegate = nil
        relayStreamCompletionDelegate = nil
        fileUploadResultDelegate = nil
        mteHelper = nil
        fileBuffer = []
        responseBuffer = Data()
        pairId = nil
        hostUrl = nil
        uploadId = nil
    }
}
