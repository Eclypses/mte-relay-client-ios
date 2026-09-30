//// The MIT License (MIT)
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
import os

private struct ActiveServerSentEventSession {
    let streamId: UUID
    let pairId: String
    let preparedRequest: RelayPreparedRequest
    let startedAt: Date
}

private actor HostPairRefillState {
    private var isRefilling = false

    func beginIfNeeded() -> Bool {
        guard !isRefilling else {
            return false
        }
        isRefilling = true
        return true
    }

    func finish() {
        isRefilling = false
    }
}

private actor HostClientSessionState {

    /// The session's identity and its routing value in one.
    ///
    /// The previous generation carried two things here: a client id and a separate,
    /// opaque routing token the relay minted for replica stickiness. Section 11 collapses
    /// them -- `X-MTE-Relay-Route` is the client id hex, derived from this token and
    /// stable for the client's life -- so there is one thing to hold and one to clear.
    private var token: Token?

    func currentToken() -> Token? {
        token
    }

    func updateToken(_ token: Token) {
        self.token = token
    }

    func clearClientId() {
        token = nil
    }

    /// What the relay told us about itself at the last auth.
    ///
    /// Nil only before the first auth: frame v2 makes discovery mandatory, because the
    /// sequence and time windows are pairing inputs.
    private var discovery: Discovery?

    /// Subjects already warned about, so a warning describing a standing condition is logged
    /// once rather than on every request.
    ///
    /// Deliberately not cleared on a re-pair: re-warning on every reconnect would turn a
    /// one-line notice into a stream of them, for a condition the caller has been told about
    /// and may have chosen to live with.
    private var warnedKeys: Set<String> = []

    func currentDiscovery() -> Discovery? {
        discovery
    }

    func updateDiscovery(_ value: Discovery) {
        discovery = value
    }

    /// True the first time `key` is seen, false afterwards.
    func shouldWarn(_ key: String) -> Bool {
        warnedKeys.insert(key).inserted
    }
}


class Host: RelayStreamCompletionDelegate, RelayStreamDelegate, FileUploadResultDelegate, FileDownloadResultDelegate, RelayServerSentEventResultDelegate, MteHelperDelegate, @unchecked Sendable {
    private static let relayTransientBackoffNanoseconds = HostRepairCoordinator.transientBackoffNanoseconds

    /// The range RelayHostSettings accepts for a keep-alive interval.
    private static let minKeepAliveInterval: TimeInterval = 60
    private static let maxKeepAliveInterval: TimeInterval = 600
    
    // MARK: Delegate methods
    func getRequestBodyStream(outputStream: OutputStream) {
        relayStreamDelegate?.getRequestBodyStream(outputStream: outputStream)
    }
    
    func streamCompletionPercentage(from relayServerUrl: String, bytesCompleted: Double, totalBytes: Double) {
        relayStreamCompletionDelegate?.streamCompletionPercentage(from: hostUrl, bytesCompleted: bytesCompleted, totalBytes: totalBytes)
    }
    
    func pairingNeeded(for newPair: Pair) async throws {
        try await PairingHelper.addPair(hostUrl: hostUrl,
                                        token: try await requireToken(),
                                        pair: newPair,
                                        mteHelper: mteHelper,
                                        httpClient: httpClient)
        mteHelper.registerNewPairedPair(newPair)
    }

    func pairRefillNeeded() {
        Task {
            await scheduleBackgroundPairRefillIfNeeded()
        }
    }
    
    // MARK: init
    init(hostUrl: String,
         relay: Relay,
         httpClient: RelayHTTPClient,
         settings: RelayHostSettings,
         settingsAreCallerConfigured: Bool = false) async throws {
        self.settingsAreCallerConfigured = settingsAreCallerConfigured
        self.effectiveKeepAliveInterval = settings.keepAliveInterval
        self.hostUrl = hostUrl
        self.hostUrlB64 = hostUrl.toBase64()
        self.httpClient = httpClient
        self.settings = settings
        self.relayStreamResponseDelegate = relay
        self.relayStreamCompletionDelegate = relay
        self.relayStreamDelegate = relay
        self.relayServerSentEventDelegate = relay
        self.mteHelper = MteHelper(settings: settings)
        self.mteHelper.delegate = self
        _ = try await setUpPairs()
        startKeepAlive()
    }
    
    deinit {
        keepAliveTask?.cancel()
        mteHelper.cleanup()
    }
    
    // MARK: Class variables
    private let logger = PackageLogger.makeLogger(for: Host.self)
    weak var relayStreamDelegate: RelayStreamDelegate?
    weak var relayStreamCompletionDelegate: RelayStreamCompletionDelegate?
    weak var relayStreamResponseDelegate: RelayStreamResponseDelegate?
    weak var relayServerSentEventDelegate: RelayServerSentEventDelegate?
    
    var hostUrl: String!
    var hostUrlB64: String!
    
    var hostStorageHelper: HostStorageHelper!
    var mteHelper: MteHelper!
    private let httpClient: RelayHTTPClient

    /// Repeating task that tells the relay this host's pairs are still wanted. Cancelled when
    /// the host goes away, and replaced rather than duplicated on a re-pair.
    private var keepAliveTask: Task<Void, Never>?

    /// Whether the caller chose this host's settings, or it is running on defaults. Discovery
    /// derives a keep-alive interval only where they expressed no preference.
    private let settingsAreCallerConfigured: Bool

    /// The interval the loop actually uses — the caller's, or one derived from the relay's
    /// session timeout. Held separately so `settings` stays what the caller asked for.
    private var effectiveKeepAliveInterval: TimeInterval
    private let requestBuilder = RelayRequestBuilder()
    private let pairingCoordinator = HostPairingCoordinator()
    private let repairCoordinator = HostRepairCoordinator()
    private let pairRefillState = HostPairRefillState()
    private let clientSessionState = HostClientSessionState()
    private let settings: RelayHostSettings
    private let streamingRelayStatusHandler = StreamingRelayStatusHandler()
    var hostPaired = false
    private var activeUploads: [UUID: FileStreamUpload] = [:]
    private var activeDownloads: [UUID: FileStreamDownload] = [:]
    private var activeServerSentEventStreams: [UUID: RelayServerSentEventStream] = [:]
    private var activeUploadPairIds: [UUID: String] = [:]
    private var activeDownloadPairIds: [UUID: String] = [:]

    private var pendingUploadContinuations: [UUID: CheckedContinuation<(Data, URLResponse), Error>] = [:]
    private var pendingDownloadContinuations: [UUID: CheckedContinuation<URLResponse, Error>] = [:]
    private var pendingServerSentEventContinuations: [UUID: CheckedContinuation<RelayServerSentEventOpenResult, Error>] = [:]
    private var cancelledUploadIds: Set<UUID> = []
    private var cancelledDownloadIds: Set<UUID> = []
    private var cancelledServerSentEventIds: Set<UUID> = []
    private var repairingReplacementPairIds: Set<String> = []
    private var activeServerSentEventSessions: [UUID: ActiveServerSentEventSession] = [:]
    // Per-operation delivery sinks for the unified `request()` streaming API. When a sink is
    // registered for a streamId, response/data/completion are delivered to it instead of the
    // shared `relayServerSentEventDelegate` (which serves the legacy openServerSentEventStream path).
    private var serverSentEventSinks: [UUID: AsyncThrowingStream<RelayResponseEvent, Error>.Continuation] = [:]
    private let continuationLock = NSLock()
    
    
    // MARK: Public functions
    /// Performs a true chunked-streaming upload using `FileStreamUpload` and
    /// the binary frame protocol.  The file is never loaded into memory; bytes
    /// are read from the app's `relayStreamDelegate`, encrypted chunk-by-chunk
    /// with MKE streaming encrypt, and piped directly to the network.
    ///
    /// Progress is reported incrementally via `relayStreamCompletionDelegate`.
    func uploadFileStream(origRequest: URLRequest,
                          unencryptedHeaders: [String]?,
                          pathnamePrefix: String?,
                          uploadId providedUploadId: UUID? = nil) async throws -> (Data, URLResponse) {
        logger.info("\n\nStarting FileStream Upload")
        let uploadId = providedUploadId ?? UUID()

        let plan: RelayStreamingPlan
        do {
            plan = try await requestBuilder.prepareStreamingRequest(
                origRequest: origRequest,
                pathnamePrefix: pathnamePrefix,
                unencryptedHeaders: unencryptedHeaders,
                token: try await requireToken(),
                mteHelper: mteHelper,
                discovery: try await requireDiscovery()
            )
        } catch {
            throw RelayClientError.from(error)
        }

        return try await withCheckedThrowingContinuation { continuation in
            storeUploadContinuation(continuation, for: uploadId)
            Task {
                do {
                    try await self.startStreamingUpload(plan: plan, uploadId: uploadId)
                } catch {
                    // An upload that failed part-way leaves its pair's encrypt state advanced
                    // past what the relay has seen -- some DATA frames were sent, the rest
                    // never will be. The pair is unusable from here whatever the cause, and
                    // recovery driven by relay status codes cannot help: there is no response
                    // to read a status from. Replace it and fail this request.
                    //
                    // The Kotlin client has always done this on its upload path.
                    self.continuationLock.lock()
                    let strandedPairId = self.activeUploadPairIds[uploadId]
                    self.continuationLock.unlock()
                    if let strandedPairId {
                        _ = await self.replaceFailedPair(pairId: strandedPairId,
                                                          relayStatusCode: 0)
                    }
                    if let cont = self.clearUploadContinuation(for: uploadId) {
                        self.continuationLock.lock()
                        self.activeUploads.removeValue(forKey: uploadId)
                        self.continuationLock.unlock()
                        cont.resume(throwing: RelayClientError.from(error))
                    }
                }
            }
        }
    }

    // Delegate from RelayFileStreamUpload
    func fileUploadResult(data: Data?, response: URLResponse?, error: Error?, uploadId: UUID, pairId: String?) {
        continuationLock.lock()
        let wasCancelled = cancelledUploadIds.remove(uploadId) != nil
        activeUploads[uploadId] = nil
        let resolvedPairId = pairId ?? activeUploadPairIds.removeValue(forKey: uploadId)
        continuationLock.unlock()

        if wasCancelled {
            return
        }

        if error != nil,
           let relayResponse = response as? HTTPURLResponse,
           let resolvedPairId = resolvedPairId,
           let recoveryDisposition = repairCoordinator.recoveryDisposition(for: relayResponse.statusCode) {
            Task {
                let relayError = await self.streamingRelayStatusHandler.handle(
                    context: StreamingRelayStatusContext(statusCode: relayResponse.statusCode,
                                                        disposition: recoveryDisposition,
                                                        message: String(data: data ?? Data(), encoding: .utf8)),
                    replacePair: { statusCode in
                        await self.replaceFailedPair(pairId: resolvedPairId,
                                                     relayStatusCode: statusCode)
                    },
                    performFullRepair: { statusCode in
                        self.mteHelper.discardPair(pairId: resolvedPairId)
                        return await self.performFullRepair(relayStatusCode: statusCode)
                    },
                    releasePair: {
                        self.finalizeReservedStreamingPair(pairId: resolvedPairId,
                                                           shouldReusePair: true)
                    }
                )

                if let continuation = self.clearUploadContinuation(for: uploadId) {
                    continuation.resume(throwing: relayError)
                    return
                }
                self.relayStreamResponseDelegate?.relayStreamResponse(from: self.hostUrl,
                                                                      data: data,
                                                                      response: response,
                                                                      error: relayError)
            }
            return
        }

        if let resolvedPairId {
            finalizeReservedStreamingPair(pairId: resolvedPairId,
                                          shouldReusePair: error == nil)
        }

        if let continuation = clearUploadContinuation(for: uploadId) {
            if let error {
                continuation.resume(throwing: RelayClientError.from(error))
                return
            }
            guard let data, let response else {
                continuation.resume(throwing: RelayClientError.networkFailure)
                return
            }
            continuation.resume(returning: (data, response))
            return
        }

        relayStreamResponseDelegate?.relayStreamResponse(from: hostUrl,
                                                         data: data,
                                                         response: response,
                                                         error: error)
    }

    func downloadFileStream(origRequest: URLRequest,
                            unencryptedHeaders: [String]?,
                            pathnamePrefix: String?,
                            downloadUrl: URL,
                            downloadId providedDownloadId: UUID? = nil) async {
        logger.info("\n\nStarting FileStream download")
        do {
            let response = try await downloadFile(request: origRequest,
                                                  downloadUrl: downloadUrl,
                                                  unencryptedHeaders: unencryptedHeaders,
                                                  pathnamePrefix: pathnamePrefix)
            relayStreamResponseDelegate?.relayStreamResponse(from: hostUrl,
                                                             data: nil,
                                                             response: response,
                                                             error: nil)
        } catch {
            relayStreamResponseDelegate?.relayStreamResponse(from: hostUrl,
                                                             data: nil,
                                                             response: nil,
                                                             error: error)
        }
    }

    func downloadFile(request: URLRequest,
                      downloadUrl: URL,
                      unencryptedHeaders: [String]?,
                      pathnamePrefix: String?,
                      downloadId providedDownloadId: UUID? = nil) async throws -> URLResponse {
        logger.info("\n\nStarting FileStream download")
        let downloadId = providedDownloadId ?? UUID()

        do {
            let parent = downloadUrl.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: downloadUrl.path) {
                try FileManager.default.removeItem(at: downloadUrl)
            }
            guard FileManager.default.createFile(atPath: downloadUrl.path, contents: nil) else {
                throw RelayClientError.fileWriteFailed(downloadUrl.path)
            }
        } catch {
            throw RelayClientError.fileWriteFailed(downloadUrl.path)
        }

        let preparedRequest: RelayPreparedRequest
        do {
            preparedRequest = try await requestBuilder.prepareRequest(origRequest: request,
                                                                      pathnamePrefix: pathnamePrefix,
                                                                      unencryptedHeaders: unencryptedHeaders,
                                                                      token: try await requireToken(),
                                                                      mteHelper: mteHelper,
                                                                      bodyEncodingStrategy: .forceUnencoded,
                                                                      discovery: try await requireDiscovery())
        } catch {
            throw RelayClientError.requestPreparationFailed
        }

        return try await withCheckedThrowingContinuation { continuation in
            storeDownloadContinuation(continuation, for: downloadId)
            self.startStreamingDownload(preparedRequest: preparedRequest,
                                        downloadUrl: downloadUrl,
                                        downloadId: downloadId)
        }
    }

    func openServerSentEventStream(request: URLRequest,
                                   unencryptedHeaders: [String]?,
                                   pathnamePrefix: String?) async throws -> RelayServerSentEventOpenResult {
        let streamId = UUID()
        let session = try await reserveServerSentEventSession(request: request,
                                                              unencryptedHeaders: unencryptedHeaders,
                                                              pathnamePrefix: pathnamePrefix,
                                                              streamId: streamId)

        return try await withCheckedThrowingContinuation { continuation in
            storeServerSentEventContinuation(continuation, for: streamId)
            startServerSentEventStream(session: session, streamId: streamId)
        }
    }

    /// Unified streaming request: prepares + sends the request and delivers the response as
    /// `RelayResponseEvent`s to a per-operation sink. Shares the same pairing, frame decode,
    /// chunked MKE decrypt, and repair-on-open machinery as `openServerSentEventStream`.
    func requestStream(request: URLRequest,
                       unencryptedHeaders: [String]?,
                       pathnamePrefix: String?) -> AsyncThrowingStream<RelayResponseEvent, Error> {
        AsyncThrowingStream { continuation in
            let streamId = UUID()
            storeServerSentEventSink(continuation, for: streamId)
            continuation.onTermination = { [weak self] termination in
                if case .cancelled = termination {
                    _ = self?.takeServerSentEventSink(for: streamId)
                    self?.cancelServerSentEventStream(streamId: streamId)
                }
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    // A pass-through route is forwarded upstream without a frame, so there is
                    // nothing for the relay to decrypt and a framed request to it cannot work.
                    // Checked before a pair is reserved: taking one for a request that will not
                    // use it removes it from the pool for nothing. Discovery is only known once
                    // pairing has happened, which is why this is not the first thing done here.
                    if try await self.requireDiscovery().isPassThrough(request.url?.path ?? "") {
                        try await self.sendPassThrough(request: request, streamId: streamId)
                        return
                    }
                    if let unencryptedHeaders, !unencryptedHeaders.isEmpty {
                        await self.warnAboutUnforwardedPlainHeaders(unencryptedHeaders)
                    }
                    let session = try await self.reserveServerSentEventSession(request: request,
                                                                               unencryptedHeaders: unencryptedHeaders,
                                                                               pathnamePrefix: pathnamePrefix,
                                                                               streamId: streamId)
                    self.startServerSentEventStream(session: session, streamId: streamId)
                } catch {
                    if let sink = self.takeServerSentEventSink(for: streamId) {
                        sink.finish(throwing: RelayClientError.from(error))
                    }
                }
            }
        }
    }

    func cancelServerSentEventStream(streamId: UUID) {
        guard let session = removeServerSentEventSession(for: streamId) else {
            return
        }
        cancelServerSentEventStream(streamId: streamId, pairId: session.pairId)
    }

    func relayServerSentEventOpened(response: URLResponse, streamId: UUID) {
        // Repair-on-open: a recoverable relay status heals the pool in the background and fails
        // the operation with a retryable error (e.g. .pairReplaced) — never a transparent resend.
        if let relayResponse = response as? HTTPURLResponse,
           let recoveryDisposition = repairCoordinator.recoveryDisposition(for: relayResponse.statusCode) {

            // Unified request() sink path.
            if let failure = takeServerSentEventSinkOpenFailure(for: streamId) {
                Task {
                    let relayError = await self.streamingRelayStatusHandler.handle(
                        context: StreamingRelayStatusContext(statusCode: relayResponse.statusCode,
                                                            disposition: recoveryDisposition,
                                                            message: nil),
                        replacePair: { statusCode in
                            await self.replaceFailedPair(pairId: failure.pairId, relayStatusCode: statusCode)
                        },
                        performFullRepair: { statusCode in
                            self.mteHelper.discardPair(pairId: failure.pairId)
                            return await self.performFullRepair(relayStatusCode: statusCode)
                        },
                        releasePair: {
                            self.finalizeServerSentEventSession(pairId: failure.pairId, shouldReusePair: true)
                        }
                    )
                    failure.sink.finish(throwing: relayError)
                }
                return
            }

            // Legacy openServerSentEventStream continuation path.
            if let failureContext = takeServerSentEventOpenFailureResources(for: streamId) {
                Task {
                    let relayError = await self.streamingRelayStatusHandler.handle(
                        context: StreamingRelayStatusContext(statusCode: relayResponse.statusCode,
                                                            disposition: recoveryDisposition,
                                                            message: nil),
                        replacePair: { statusCode in
                            await self.replaceFailedPair(pairId: failureContext.pairId,
                                                         relayStatusCode: statusCode)
                        },
                        performFullRepair: { statusCode in
                            self.mteHelper.discardPair(pairId: failureContext.pairId)
                            return await self.performFullRepair(relayStatusCode: statusCode)
                        },
                        releasePair: {
                            self.finalizeServerSentEventSession(pairId: failureContext.pairId,
                                                                shouldReusePair: true)
                        }
                    )

                    failureContext.continuation.resume(throwing: relayError)
                }
                return
            }
        }

        // Normal open: deliver to the request() sink if present, else the shared delegate.
        if let sink = peekServerSentEventSink(for: streamId) {
            if let httpResponse = response as? HTTPURLResponse {
                sink.yield(.response(httpResponse))
            }
            return
        }

        relayServerSentEventDelegate?.relayServerSentEventDidReceiveResponse(from: hostUrl,
                                                                             streamId: streamId,
                                                                             response: response)
        if let continuation = clearServerSentEventContinuation(for: streamId) {
            continuation.resume(returning: RelayServerSentEventOpenResult(streamId: streamId,
                                                                          response: response))
        }
    }

    func relayServerSentEventData(_ data: Data, streamId: UUID) {
        if let sink = peekServerSentEventSink(for: streamId) {
            sink.yield(.chunk(data))
            return
        }
        relayServerSentEventDelegate?.relayServerSentEventDidReceiveData(from: hostUrl,
                                                                         streamId: streamId,
                                                                         data: data)
    }

    func relayServerSentEventCompleted(response: URLResponse?,
                                       error: Error?,
                                       streamId: UUID,
                                       pairId: String?,
                                       didDeliverData: Bool) {
        continuationLock.lock()
        let wasCancelled = cancelledServerSentEventIds.remove(streamId) != nil
        activeServerSentEventStreams[streamId] = nil
        continuationLock.unlock()

        if let sink = takeServerSentEventSink(for: streamId) {
            if let error, !wasCancelled {
                sink.finish(throwing: RelayClientError.from(error))
            } else {
                sink.finish()
            }
        } else {
            if let response, !wasCancelled {
                relayServerSentEventDelegate?.relayServerSentEventDidComplete(from: hostUrl,
                                                                              streamId: streamId,
                                                                              response: response)
            }

            if let continuation = clearServerSentEventContinuation(for: streamId) {
                if let error {
                    continuation.resume(throwing: RelayClientError.from(error))
                } else if let response {
                    continuation.resume(returning: RelayServerSentEventOpenResult(streamId: streamId,
                                                                                  response: response))
                } else {
                    continuation.resume(throwing: RelayClientError.networkFailure)
                }
            }
        }

        let completedSession = removeServerSentEventSession(for: streamId)
        let resolvedPairId = pairId ?? completedSession?.pairId
        if let resolvedPairId {
            finalizeServerSentEventSession(pairId: resolvedPairId,
                                           shouldReusePair: error == nil && !wasCancelled)
        }
    }

    // Delegate from RelayFileStreamDownload
    func fileDownloadResult(storedFileUrl: URL?, response: URLResponse?, error: (any Error)?, downloadId: UUID, pairId: String?) {
        continuationLock.lock()
        let wasCancelled = cancelledDownloadIds.remove(downloadId) != nil
        activeDownloads[downloadId] = nil
        let resolvedPairId = pairId ?? activeDownloadPairIds.removeValue(forKey: downloadId)
        continuationLock.unlock()

        if wasCancelled {
            return
        }

        if error != nil,
           let relayResponse = response as? HTTPURLResponse,
           let resolvedPairId = resolvedPairId,
           let recoveryDisposition = repairCoordinator.recoveryDisposition(for: relayResponse.statusCode) {
            Task {
                let relayError = await self.streamingRelayStatusHandler.handle(
                    context: StreamingRelayStatusContext(statusCode: relayResponse.statusCode,
                                                        disposition: recoveryDisposition,
                                                        message: nil),
                    replacePair: { statusCode in
                        await self.replaceFailedPair(pairId: resolvedPairId,
                                                     relayStatusCode: statusCode)
                    },
                    performFullRepair: { statusCode in
                        self.mteHelper.discardPair(pairId: resolvedPairId)
                        return await self.performFullRepair(relayStatusCode: statusCode)
                    },
                    releasePair: {
                        self.finalizeReservedStreamingPair(pairId: resolvedPairId,
                                                           shouldReusePair: true)
                    }
                )

                if let continuation = self.clearDownloadContinuation(for: downloadId) {
                    continuation.resume(throwing: relayError)
                    return
                }
                self.relayStreamResponseDelegate?.relayStreamResponse(from: self.hostUrl,
                                                                      data: nil as Data?,
                                                                      response: response,
                                                                      error: relayError)
            }
            return
        }

        if let resolvedPairId {
            finalizeReservedStreamingPair(pairId: resolvedPairId,
                                          shouldReusePair: error == nil)
        }

        if let continuation = clearDownloadContinuation(for: downloadId) {
            if let error {
                continuation.resume(throwing: RelayClientError.from(error))
                return
            }
            guard let response else {
                continuation.resume(throwing: RelayClientError.networkFailure)
                return
            }
            continuation.resume(returning: response)
            return
        }

        let storedFilePath = storedFileUrl?.path ?? ""
        let jsonObject: [String: Any] = [
            "success": true,
            "downloadLocation": "\(storedFilePath)"
        ]

        if let jsonData = try? JSONSerialization.data(withJSONObject: jsonObject, options: .prettyPrinted) {
            relayStreamResponseDelegate?.relayStreamResponse(from: hostUrl,
                                                             data: jsonData,
                                                             response: response,
                                                             error: error)
        }
    }

    func rePairHost() async throws {
        _ = mteHelper.discardAvailablePairs()
        // A re-pair replaces the pairs the loop was maintaining, so restart it against the new
        // set rather than leaving it touching pair ids the server has just forgotten.
        stopKeepAlive()
        // Only restart the loop if the re-pair actually produced a session. Restarting on the
        // way out of a throw leaves a timer running for a host with no usable pairs; harmless
        // today only because sendKeepAlive guards on an empty pool, which is a guarantee made
        // somewhere else.
        var rePairSucceeded = false
        defer {
            self.persistHostSession()
            if rePairSucceeded {
                self.startKeepAlive()
            }
        }

        var token = await currentToken()
        if token == nil {
            token = try await authenticate(presenting: nil)
        }

        var repairedPairs = try makePairs(count: settings.basePairs)

        do {
            try await PairingHelper.addPairs(hostUrl: hostUrl,
                                             token: try requireTokenValue(token),
                                             pairs: repairedPairs,
                                             mteHelper: mteHelper,
                                             httpClient: httpClient)
        } catch {
            logger.info("Re-pair failed for existing client session. Refreshing relay client session for \(self.hostUrl!)")
            token = try await authenticate(presenting: token)
            repairedPairs = try makePairs(count: settings.basePairs)
            try await PairingHelper.addPairs(hostUrl: hostUrl,
                                             token: try requireTokenValue(token),
                                             pairs: repairedPairs,
                                             mteHelper: mteHelper,
                                             httpClient: httpClient)
        }

        for pair in repairedPairs {
            mteHelper.registerNewPairedPair(pair)
            mteHelper.addRepairedPairToAvailable(pair)
        }
        rePairSucceeded = true
    }

    func cancelAllStreamingOperations() {
        continuationLock.lock()

        cancelledUploadIds.formUnion(activeUploads.keys)
        cancelledDownloadIds.formUnion(activeDownloads.keys)
        cancelledServerSentEventIds.formUnion(activeServerSentEventStreams.keys)

        let uploads = activeUploads.values
        let downloads = activeDownloads.values
        let serverSentEventStreams = activeServerSentEventStreams.values
        let uploadPairIds = Array(activeUploadPairIds.values)
        let downloadPairIds = Array(activeDownloadPairIds.values)
        activeUploads.removeAll()
        activeDownloads.removeAll()
        activeServerSentEventStreams.removeAll()
        activeUploadPairIds.removeAll()
        activeDownloadPairIds.removeAll()

        let uploadContinuations = pendingUploadContinuations.values
        let downloadContinuations = pendingDownloadContinuations.values
        let serverSentEventContinuations = pendingServerSentEventContinuations.values
        pendingUploadContinuations.removeAll()
        pendingDownloadContinuations.removeAll()
        pendingServerSentEventContinuations.removeAll()

        let serverSentEventSessions = activeServerSentEventSessions.values
        activeServerSentEventSessions.removeAll()

        continuationLock.unlock()

        uploads.forEach { $0.cancel() }
        downloads.forEach { $0.cancel() }
        serverSentEventStreams.forEach { $0.cancel() }

        uploadContinuations.forEach { $0.resume(throwing: RelayClientError.operationCancelled) }
        downloadContinuations.forEach { $0.resume(throwing: RelayClientError.operationCancelled) }
        serverSentEventContinuations.forEach { $0.resume(throwing: RelayClientError.operationCancelled) }

        for pairId in uploadPairIds {
            finalizeReservedStreamingPair(pairId: pairId,
                                          shouldReusePair: false)
        }

        for pairId in downloadPairIds {
            finalizeReservedStreamingPair(pairId: pairId,
                                          shouldReusePair: false)
        }

        for pairId in serverSentEventSessions.map(\ .pairId) {
            finalizeServerSentEventSession(pairId: pairId,
                                           shouldReusePair: false)
        }
    }
    
    
    //MARK: Private functions

    /// Creates a `FileStreamUpload`, wires its delegates to `self`, stores it
    /// in `activeUploads`, and starts the streaming upload.  Does NOT touch
    /// `pendingUploadContinuations` — continuation lifecycle is managed by the
    /// callers (`uploadFileStream` for fresh uploads, `fileUploadResult` retry
    /// for rePair retries).
    private func startStreamingUpload(plan: RelayStreamingPlan, uploadId: UUID) async throws {
        let fileUpload = FileStreamUpload(hostUrl: hostUrl, mteHelper: mteHelper, uploadId: uploadId, httpClient: httpClient)
        fileUpload.relayStreamDelegate        = self
        fileUpload.relayStreamCompletionDelegate = self
        fileUpload.fileUploadResultDelegate   = self

        continuationLock.lock()
        activeUploads[uploadId] = fileUpload
        activeUploadPairIds[uploadId] = plan.pairId.text
        continuationLock.unlock()

        try await fileUpload.uploadStream(plan: plan)
    }

    /// Creates a `FileStreamDownload`, wires delegates to `self`, stores it in
    /// `activeDownloads`, and starts chunked streaming download. Continuation
    /// lifecycle is managed by callers (`downloadFile` and retry flows).
    private func startStreamingDownload(preparedRequest: RelayPreparedRequest,
                                        downloadUrl: URL,
                                        downloadId: UUID) {
        let fileDownload = FileStreamDownload(hostUrl: hostUrl,
                                              mteHelper: mteHelper,
                                              downloadId: downloadId,
                                              httpClient: httpClient)
        fileDownload.relayStreamCompletionDelegate = self
        fileDownload.fileDownloadResultDelegate = self

        continuationLock.lock()
        activeDownloads[downloadId] = fileDownload
        activeDownloadPairIds[downloadId] = preparedRequest.pairId.text
        continuationLock.unlock()

        fileDownload.downloadStream(request: preparedRequest.request,
                                    downloadUrl: downloadUrl,
                                    pairId: preparedRequest.pairId.text)
    }

    /// Sends a request the relay forwards upstream unframed, and feeds the result to the
    /// caller's stream exactly as a framed response would be.
    ///
    /// The caller's headers all travel as ordinary headers — there is no encrypted channel to
    /// split them across — and the transport's cookie store applies as it does to framed
    /// traffic, since both come from the one client.
    private func sendPassThrough(request: URLRequest, streamId: UUID) async throws {
        logger.debug("Pass-through route; sending unframed.")
        let (data, response) = try await httpClient.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw RelayClientError.invalidRelayResponse
        }
        guard let sink = takeServerSentEventSink(for: streamId) else { return }
        sink.yield(.response(httpResponse))
        if !data.isEmpty {
            sink.yield(.chunk(data))
        }
        sink.finish()
    }

    private func startServerSentEventStream(session: ActiveServerSentEventSession,
                                            streamId: UUID) {
        let stream = RelayServerSentEventStream(hostUrl: hostUrl,
                                                mteHelper: mteHelper,
                                                streamId: streamId,
                                                httpClient: httpClient)
        stream.resultDelegate = self

        continuationLock.lock()
        activeServerSentEventStreams[streamId] = stream
        continuationLock.unlock()

        stream.openStream(request: session.preparedRequest.request,
                          pairId: session.pairId)
    }

    /// Pairs with the relay, inheriting what the last launch left behind.
    ///
    /// Section 11 made the client authoritative over its own pairs: the relay refreshes every
    /// pair it holds for a client id in one operation and deletes only what the client names.
    /// Nothing is pruned behind a live client's back -- which is the point -- so a client that
    /// never names a pair it has finished with keeps paying for it.
    ///
    /// Frame v2 also keeps the client id across launches, and each launch pairs a fresh pool.
    /// So the ids the previous launch wrote are owed to the relay before anything else
    /// happens, and a 490 `pair_limit` here is the relay saying that debt has come due: the
    /// registry's action for it is to flush the drop list through keep-alive and retry once.
    fileprivate func setUpPairs() async throws -> HostStorageHelper {
        await inheritOrphanedPairs()
        do {
            return try await pairOnce()
        } catch {
            guard isPairLimit(error) else {
                throw Host.pairingError(hostUrl: self.hostUrl, cause: error)
            }
            logger.info("The relay refused pairing with 490 pair_limit; flushing the drop list and retrying once.")
            await flushDropList()
            do {
                return try await pairOnce()
            } catch {
                // Once, then stop growing. A second refusal means the ceiling is real rather
                // than this client's unreturned pairs, and retrying would only add to it.
                throw Host.pairingError(hostUrl: self.hostUrl, cause: error)
            }
        }
    }

    /// Wraps a pairing failure without destroying a more specific one.
    ///
    /// Flattening everything into `pairingFailed` loses the case a caller can actually act
    /// on. The keychain failure is the one that matters: an unsigned app fails here on its
    /// first request, the message says exactly that, and the error surface has
    /// `statePersistenceFailed` for it -- but a caller catching that case never matched,
    /// because it had already been turned into a `pairingFailed` whose text merely mentioned
    /// persistence. `incompatibleRelay` was lost the same way.
    private static func pairingError(hostUrl: String?, cause: Error) -> Error {
        if let known = cause as? RelayClientError {
            switch known {
            case .statePersistenceFailed, .incompatibleRelay, .licenseCheckFailed:
                return known
            default:
                break
            }
        }
        return RelayClientError.pairingFailed(
            "\(hostUrl ?? "the relay") pairing failed: \(cause.localizedDescription)")
    }

    /// Takes on what the previous launch left on the relay, so it can be handed back.
    ///
    /// The ids are all that was kept; the MTE state was not, and could not be resumed. They
    /// exist only to be deleted.
    private func inheritOrphanedPairs() async {
        // On a cold start the coordinator has not built the storage helper yet, and that is
        // precisely when the previous launch's ids matter. Reading the record here costs one
        // keychain lookup; the coordinator's own read is unaffected.
        if hostStorageHelper == nil {
            hostStorageHelper = try? await HostStorageHelper(hostB64: hostUrlB64)
        }
        let stored = hostStorageHelper?.storedPairIds ?? []
        guard !stored.isEmpty else { return }
        logger.info("Inheriting \(stored.count) pairs from a previous session to hand back.")
        mteHelper.oweDrops(stored)
    }

    /// Whether this error is the relay refusing because the client holds too many pairs.
    private func isPairLimit(_ error: Error) -> Bool {
        // The reason, not the code: 490 pair_limit is recoverable and 490 profile_mismatch is
        // a build disagreement no retry fixes. The reason reaches here because the control
        // plane reads X-MTE-Relay-Error.
        return error.localizedDescription.contains("pair_limit")
    }

    /// Sends whatever is owed, now, without waiting for the next keep-alive tick.
    private func flushDropList() async {
        let drop = await mteHelper.pendingDropIds(limit: maxPairsPerClient())
        guard !drop.isEmpty else {
            logger.info("Nothing owed to flush; the ceiling is not this client's unreturned pairs.")
            return
        }
        // Authenticating rather than reusing a token: pairing failed, so this host may not
        // hold one yet. Presenting the stored id keeps the client id, and with it the right
        // to name these pairs.
        var token = await currentToken()
        if token == nil {
            token = try? await PairingHelper.verifyRelayServer(
                hostUrl: hostUrl,
                currentClientId: hostStorageHelper?.storedHost?.clientId ?? "",
                httpClient: httpClient).token
        }
        guard let token else { return }

        if await PairingHelper.keepAlive(hostUrl: hostUrl,
                                          token: token,
                                          drop: drop,
                                          httpClient: httpClient) {
            mteHelper.acknowledgeDrops(drop)
        }
    }

    private func pairOnce() async throws -> HostStorageHelper {
        do {
            let storageHelper = try await pairingCoordinator.setUpPairs(httpClient: httpClient,
                                                                        hostUrl: hostUrl,
                                                                        hostUrlB64: hostUrlB64,
                                                                        settings: settings,
                                                                        currentToken: await currentToken(),
                                                                        mteHelper: mteHelper,
                                                                        updateToken: { [weak self] token in
                                                                            await self?.updateToken(token)
                                                                        },
                                                                        applyDiscovery: { [weak self] discovery in
                                                                            try await self?.applyDiscovery(discovery)
                                                                        },
                                                                        persistHostSession: { [weak self] in
                                                                            self?.persistHostSession()
                                                                        })
            hostStorageHelper = storageHelper

            if let storedHost = hostStorageHelper.storedHost, !storedHost.clientId.isEmpty {
                logger.info("Successfully paired with persisted clientId for \(self.hostUrl!)")
            } else {
                logger.info("Successfully paired with \(self.hostUrl!)")
            }
            return storageHelper
        }
    }
    
    /// Starts the keep-alive loop, replacing any loop already running for this host.
    ///
    /// The relay expires a client's pair state after an idle timeout. A client that goes quiet
    /// — a backgrounded app, a user reading a screen — otherwise returns to pairs the server
    /// has forgotten and pays for a re-pair on its next request. `keepAliveInterval` was a
    /// public, validated setting that nothing acted on before this.
    /// Adopts the timing the relay reports, where the caller expressed no preference.
    ///
    /// Nothing here fails a session: a client that ignored all of it still works, just less
    /// well matched to the server it is talking to.
    private func applyTuning(_ discovery: Discovery) {
        // Relay deployment policy rather than protocol, so it stays in the raw document
        // rather than widening the shared type SocketX also consumes.
        guard let timeoutSeconds = discovery.intMember("sessionTimeoutSeconds"),
              timeoutSeconds > 0 else { return }

        // A third of the server's idle timeout, so a pair is touched twice before it can
        // expire, clamped to the range the settings type accepts.
        let third = TimeInterval(timeoutSeconds) / 3
        let derived = min(max(third, Host.minKeepAliveInterval), Host.maxKeepAliveInterval)

        if !settingsAreCallerConfigured {
            if derived != effectiveKeepAliveInterval {
                effectiveKeepAliveInterval = derived
                logger.debug("Keep-alive interval derived from the relay's session timeout")
            }
        } else if effectiveKeepAliveInterval > third {
            Task { [weak self] in
                guard let self, await self.shouldWarn("keepalive-longer-than-timeout") else { return }
                self.warn("Keep-alive interval is longer than a third of the relay's session "
                          + "timeout, so pairs can expire between keep-alives.")
            }
        }

        if third < Host.minKeepAliveInterval {
            Task { [weak self] in
                guard let self, await self.shouldWarn("relay-timeout-too-short") else { return }
                self.warn("The relay's session timeout is short enough that a third of it is "
                          + "below the minimum keep-alive interval, so pairs may expire "
                          + "between keep-alives.")
            }
        }
    }

    /// Warnings for configurations that will not do what the caller appears to expect. None of
    /// them stop a request; each is emitted once per subject for the life of the session.
    private func applyWarnings(_ discovery: Discovery) async {
        // A relay that forwards cookies cannot do so for a client sending none, and the
        // symptom is an origin behaving as though nobody is signed in — far from the switch.
        if discovery.boolMember("forwardBrowserCookies") == true,
           !httpClientSendsCookies,
           await shouldWarn("cookies-disabled-but-forwarded") {
            warn("Cookies are disabled on this client, but the relay forwards them to the "
                 + "origin. No cookie will reach it, so anything the origin authenticates "
                 + "with a cookie will behave as though nobody is signed in.")
        }

        if let cap = discovery.maxPairsPerClient,
           settings.maxPairs > cap,
           await shouldWarn("max-pairs-capped") {
            warn("The relay allows fewer pairs per client than this host is configured for.")
        }
    }

    /// Warns once per name that a header the caller asked to send in the clear will not reach
    /// the origin, because the relay's own allowlist does not cover it.
    ///
    /// This is the failure the denylist cannot prevent: the header is exposed on the hop and
    /// then dropped, so the caller pays the privacy cost and gets none of the benefit. Silent
    /// otherwise — the request still succeeds, and the operator decides what is forwarded.
    func warnAboutUnforwardedPlainHeaders(_ names: [String]) async {
        guard RelayWarnings.enabled, !names.isEmpty else { return }
        guard let discovery = await currentDiscovery() else { return }
        for name in names {
            // nil means the relay states no list at all; saying nothing is not a promise that
            // nothing is forwarded, so there is nothing to warn about.
            guard discovery.forwardsPlainHeader(name) == false else { continue }
            guard await shouldWarn("plain-not-forwarded:" + name.lowercased()) else { continue }
            warn("A header is sent unencrypted to this relay but the relay does not forward it "
                 + "to the origin, so it is exposed on the hop and never arrives. Ask whoever "
                 + "operates the relay to allow it, or stop sending it in the clear.")
        }
    }

    /// Whether relay traffic carries cookies, read from the transport's own configuration
    /// rather than a flag of ours — the platform's setting is the one that decides.
    private var httpClientSendsCookies: Bool {
        final class Probe: NSObject, URLSessionDelegate {}
        let session = httpClient.makeStreamingSession(delegate: Probe(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return session.configuration.httpShouldSetCookies
            && session.configuration.httpCookieStorage != nil
    }

    private func startKeepAlive() {
        keepAliveTask?.cancel()
        let interval = effectiveKeepAliveInterval
        keepAliveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                } catch {
                    return // cancelled while sleeping
                }
                guard let self, !Task.isCancelled else { return }
                await self.sendKeepAlive()
            }
        }
    }

    private func stopKeepAlive() {
        keepAliveTask?.cancel()
        keepAliveTask = nil
    }

    private func sendKeepAlive() async {
        guard let token = await currentToken() else {
            // The session was torn down. The loop keeps running: pairing may complete before
            // the next tick.
            return
        }
        // Capped at what the relay will accept in one body; the remainder goes next tick.
        let drop = await mteHelper.pendingDropIds(limit: maxPairsPerClient())
        guard !mteHelper.allPairIds().isEmpty || !drop.isEmpty else {
            // Nothing to refresh and nothing owed. Not the same as having no pairs: a client
            // that discarded its last pair still owes the relay the drop.
            return
        }

        // One call refreshes every pair this client holds and deletes the ones named. The
        // relay does not prune a live client's pairs on its own, so a discard this client made
        // is only real once it has been named here.
        let accepted = await PairingHelper.keepAlive(hostUrl: hostUrl,
                                                     token: token,
                                                     drop: drop,
                                                     httpClient: httpClient)
        if accepted {
            // Only what was sent. A discard made while this call was in flight is still owed,
            // and clearing the whole list would lose it with nothing left to name it.
            mteHelper.acknowledgeDrops(drop)
        }
    }

    /// Discards every pair and tells the relay so, in one keep-alive, now.
    ///
    /// Used by the paths that abandon a whole pool. Those cannot wait for the next tick: they
    /// are about to clear or replace the client id, and the drop list is addressed by it.
    ///
    /// Best effort. A relay that refuses leaves the pairs to age out, which is the same
    /// outcome as not trying and is no worse than the caller was already facing.
    private func handBackEveryPair(under token: Token? = nil) async {
        mteHelper.discardAllPairs()
        let drop = await mteHelper.pendingDropIds(limit: maxPairsPerClient())
        let resolved: Token?
        if let token {
            resolved = token
        } else {
            resolved = await currentToken()
        }
        guard !drop.isEmpty, let token = resolved else { return }

        if await PairingHelper.keepAlive(hostUrl: hostUrl,
                                          token: token,
                                          drop: drop,
                                          httpClient: httpClient) {
            mteHelper.acknowledgeDrops(drop)
        } else {
            logger.info("The relay did not accept the drop list; \(drop.count) pairs will age out instead.")
        }
    }

    /// What the relay accepts in one drop list, and the ceiling this client is spending against.
    ///
    /// Falls back to the section 11 default when discovery is silent, which is only before the
    /// first auth.
    private func maxPairsPerClient() async -> Int {
        await currentDiscovery()?.intMember("maxPairsPerClient") ?? 200
    }

    private func persistHostSession() {
        Task {
            guard let hostStorageHelper else {
                return
            }

            do {
                // The pair ids go with the id that owns them, so the next launch can hand
                // back whatever this one leaves behind.
                try await hostStorageHelper.storeClientId(await currentToken()?.text ?? "",
                                                          pairIds: mteHelper.allPairIds())
            } catch {
                logger.error("Unable to persist relay host session: \(error.localizedDescription)")
            }
        }
    }

    private func replaceFailedPair(pairId: String,
                                   relayStatusCode: Int) async -> RelayClientError {
        mteHelper.discardPair(pairId: pairId)

        do {
            let replacementPair = try makePairs(count: 1)[0]
            try await PairingHelper.addPair(hostUrl: hostUrl,
                                            token: try await requireToken(),
                                            pair: replacementPair,
                                            mteHelper: mteHelper,
                                            httpClient: httpClient)
            mteHelper.registerNewPairedPair(replacementPair)
            mteHelper.addRepairedPairToAvailable(replacementPair)
            persistHostSession()
            return .pairReplaced(relayStatusCode)
        } catch {
            if parsedRelayStatusCode(from: error) == 564 {
                return await performFullRepair(relayStatusCode: 564)
            }
            return .pairReplaceFailed(relayStatusCode)
        }
    }

    private func performFullRepair(relayStatusCode: Int) async -> RelayClientError {
        // Before clearing the id, not after. The drop list is addressed by client id, so once
        // it is gone this client can no longer name its own pairs and they sit on the relay
        // until they age out -- counting against maxPairsPerClient the whole time.
        await handBackEveryPair()
        await clearClientId()

        do {
            try await rePairHost()
            return .fullRepairSuccess(relayStatusCode)
        } catch {
            return .fullRepairCatastrophic(relayStatusCode)
        }
    }

    private func parsedRelayStatusCode(from error: Error) -> Int? {
        let description = error.localizedDescription
        guard let markerRange = description.range(of: "Error Code: ") else {
            return nil
        }

        let suffix = description[markerRange.upperBound...]
        let digits = suffix.prefix { $0.isNumber }
        return Int(digits)
    }

    private func storeUploadContinuation(_ continuation: CheckedContinuation<(Data, URLResponse), Error>, for uploadId: UUID) {
        continuationLock.lock()
        pendingUploadContinuations[uploadId] = continuation
        continuationLock.unlock()
    }

    private func clearUploadContinuation(for uploadId: UUID) -> CheckedContinuation<(Data, URLResponse), Error>? {
        continuationLock.lock()
        defer { continuationLock.unlock() }
        return pendingUploadContinuations.removeValue(forKey: uploadId)
    }

    private func storeDownloadContinuation(_ continuation: CheckedContinuation<URLResponse, Error>, for downloadId: UUID) {
        continuationLock.lock()
        pendingDownloadContinuations[downloadId] = continuation
        continuationLock.unlock()
    }

    private func clearDownloadContinuation(for downloadId: UUID) -> CheckedContinuation<URLResponse, Error>? {
        continuationLock.lock()
        defer { continuationLock.unlock() }
        return pendingDownloadContinuations.removeValue(forKey: downloadId)
    }

    private func storeServerSentEventContinuation(_ continuation: CheckedContinuation<RelayServerSentEventOpenResult, Error>, for streamId: UUID) {
        continuationLock.lock()
        pendingServerSentEventContinuations[streamId] = continuation
        continuationLock.unlock()
    }

    private func clearServerSentEventContinuation(for streamId: UUID) -> CheckedContinuation<RelayServerSentEventOpenResult, Error>? {
        continuationLock.lock()
        defer { continuationLock.unlock() }
        return pendingServerSentEventContinuations.removeValue(forKey: streamId)
    }

    private func takeServerSentEventOpenFailureResources(for streamId: UUID) -> (pairId: String, continuation: CheckedContinuation<RelayServerSentEventOpenResult, Error>)? {
        continuationLock.lock()
        cancelledServerSentEventIds.insert(streamId)
        let stream = activeServerSentEventStreams.removeValue(forKey: streamId)
        let continuation = pendingServerSentEventContinuations.removeValue(forKey: streamId)
        let session = activeServerSentEventSessions.removeValue(forKey: streamId)
        continuationLock.unlock()

        stream?.cancel()

        guard let continuation, let session else {
            return nil
        }

        return (session.pairId, continuation)
    }

    private func storeServerSentEventSink(_ sink: AsyncThrowingStream<RelayResponseEvent, Error>.Continuation,
                                          for streamId: UUID) {
        continuationLock.lock()
        serverSentEventSinks[streamId] = sink
        continuationLock.unlock()
    }

    private func peekServerSentEventSink(for streamId: UUID) -> AsyncThrowingStream<RelayResponseEvent, Error>.Continuation? {
        continuationLock.lock()
        defer { continuationLock.unlock() }
        return serverSentEventSinks[streamId]
    }

    private func takeServerSentEventSink(for streamId: UUID) -> AsyncThrowingStream<RelayResponseEvent, Error>.Continuation? {
        continuationLock.lock()
        defer { continuationLock.unlock() }
        return serverSentEventSinks.removeValue(forKey: streamId)
    }

    /// Sink analogue of `takeServerSentEventOpenFailureResources`: only mutates state when a
    /// request() sink is registered for `streamId`, so the legacy continuation path is untouched.
    private func takeServerSentEventSinkOpenFailure(for streamId: UUID)
        -> (pairId: String, sink: AsyncThrowingStream<RelayResponseEvent, Error>.Continuation)? {
        continuationLock.lock()
        guard let sink = serverSentEventSinks.removeValue(forKey: streamId) else {
            continuationLock.unlock()
            return nil
        }
        cancelledServerSentEventIds.insert(streamId)
        let stream = activeServerSentEventStreams.removeValue(forKey: streamId)
        let session = activeServerSentEventSessions.removeValue(forKey: streamId)
        continuationLock.unlock()

        stream?.cancel()

        guard let session else {
            sink.finish(throwing: RelayClientError.invalidRelayResponse)
            return nil
        }
        return (session.pairId, sink)
    }

    private func reserveServerSentEventSession(request: URLRequest,
                                               unencryptedHeaders: [String]?,
                                               pathnamePrefix: String?,
                                               streamId: UUID) async throws -> ActiveServerSentEventSession {
        let preparedRequest = try await requestBuilder.prepareRequest(origRequest: request,
                                                                      pathnamePrefix: pathnamePrefix,
                                                                      unencryptedHeaders: unencryptedHeaders,
                                                                      token: try await requireToken(),
                                                                      mteHelper: mteHelper,
                                                                      bodyEncodingStrategy: .detectFromRequestBody,
                                                                      discovery: try await requireDiscovery())

        let session = ActiveServerSentEventSession(streamId: streamId,
                                                   pairId: preparedRequest.pairId.text,
                                                   preparedRequest: preparedRequest,
                                                   startedAt: Date())

        storeServerSentEventSession(session)
        return session
    }

    private func removeServerSentEventSession(for streamId: UUID) -> ActiveServerSentEventSession? {
        continuationLock.lock()
        defer { continuationLock.unlock() }
        return activeServerSentEventSessions.removeValue(forKey: streamId)
    }

    private func releaseServerSentEventSession(pairId: String, persistStates: Bool) {
        mteHelper.releasePair(pairId: pairId,
                              discardIfPoolIsAtCapacity: true)
        if persistStates {
            persistHostSession()
        }
    }

    private func finalizeServerSentEventSession(pairId: String,
                                                shouldReusePair: Bool) {
        let finalizer = ServerSentEventPairFinalizer(releasePair: { [weak self] pairId in
            self?.releaseServerSentEventSession(pairId: pairId, persistStates: false)
        }, discardPair: { [weak self] pairId in
            self?.mteHelper.discardPair(pairId: pairId)
        }, persistStates: { [weak self] in
            self?.persistHostSession()
        }, scheduleRepair: { [weak self] pairId in
            self?.scheduleReplacementPairRepair(replacedPairId: pairId)
        })

        finalizer.finalize(pairId: pairId, shouldReusePair: shouldReusePair)
    }

    private func finalizeReservedStreamingPair(pairId: String,
                                               shouldReusePair: Bool) {
        let finalizer = ReservedPairFinalizer(releasePair: { [weak self] pairId in
            self?.mteHelper.releasePair(pairId: pairId,
                                        discardIfPoolIsAtCapacity: true)
        }, discardPair: { [weak self] pairId in
            self?.mteHelper.discardPair(pairId: pairId)
        }, persistStates: { [weak self] in
            self?.persistHostSession()
        }, scheduleRepair: { [weak self] pairId in
            self?.scheduleReplacementPairRepair(replacedPairId: pairId)
        })

        finalizer.finalize(pairId: pairId, shouldReusePair: shouldReusePair)
    }

    private func scheduleReplacementPairRepair(replacedPairId pairId: String) {
        guard mteHelper.pairPoolInventory().availableCount < settings.minPairs else {
            return
        }

        guard markReplacementPairRepairStarted(pairId: pairId) else {
            return
        }

        Task {
            defer {
                self.markReplacementPairRepairFinished(pairId: pairId)
            }

            do {
                let repairedPair = try self.makePairs(count: 1)[0]
                try await PairingHelper.addPair(hostUrl: self.hostUrl,
                                                token: try await self.requireToken(),
                                                pair: repairedPair,
                                                mteHelper: self.mteHelper,
                                                httpClient: self.httpClient)
                self.mteHelper.registerNewPairedPair(repairedPair)
                self.mteHelper.addRepairedPairToAvailable(repairedPair)
                self.persistHostSession()
            } catch {
                self.logger.error("Unable to repair replacement pair after terminal stream event: \(error.localizedDescription)")
            }
        }
    }

    private func scheduleBackgroundPairRefillIfNeeded() async {
        guard await pairRefillState.beginIfNeeded() else {
            return
        }

        defer {
            Task {
                await self.pairRefillState.finish()
            }
        }

        let refillCount = mteHelper.pairRefillRequestCount()
        guard refillCount > 0 else {
            return
        }

        do {
            let newPairs = try makePairs(count: refillCount)
            try await PairingHelper.addPairs(hostUrl: hostUrl,
                                             token: try await requireToken(),
                                             pairs: newPairs,
                                             mteHelper: mteHelper,
                                             httpClient: httpClient)
            for pair in newPairs {
                mteHelper.addRepairedPairToAvailable(pair)
            }
            persistHostSession()
        } catch {
            logger.error("Unable to refill pair capacity for host \(hostUrl ?? "unknown"): \(error.localizedDescription)")
        }
    }

    private func markReplacementPairRepairStarted(pairId: String) -> Bool {
        continuationLock.lock()
        defer { continuationLock.unlock() }
        return repairingReplacementPairIds.insert(pairId).inserted
    }

    private func markReplacementPairRepairFinished(pairId: String) {
        continuationLock.lock()
        repairingReplacementPairIds.remove(pairId)
        continuationLock.unlock()
    }

    /// The session's token, or nil before the first auth.
    private func currentToken() async -> Token? {
        await clientSessionState.currentToken()
    }

    /// The session's token, or a thrown error. Reaching a request without one is a
    /// programming error rather than a relay that said nothing.
    private func requireToken() async throws -> Token {
        guard let token = await clientSessionState.currentToken() else {
            throw "No relay session for \(hostUrl ?? "the relay"); authenticate first.".relayError
        }
        return token
    }

    func currentDiscovery() async -> Discovery? {
        await clientSessionState.currentDiscovery()
    }

    /// Discovery is mandatory in frame v2: the frame bound and both pairing windows come
    /// from it, so a session without it cannot build a request at all.
    func requireDiscovery() async throws -> Discovery {
        guard let discovery = await clientSessionState.currentDiscovery() else {
            throw "No discovery for \(hostUrl ?? "the relay"); authenticate first.".relayError
        }
        return discovery
    }

    func shouldWarn(_ key: String) async -> Bool {
        await clientSessionState.shouldWarn(key)
    }

    /// Adopts what the relay reported, failing the session only for the conditions that would
    /// otherwise surface as an unexplained pairing error.
    private func applyDiscovery(_ discovery: Discovery) async throws {
        await clientSessionState.updateDiscovery(discovery)

        let warnings = try RelayDiscoveryChecks.assertCompatible(
            origin: hostUrl,
            discovery: discovery,
            clientProfile: MteProfileSource.profile,
            clientKyberStrength: MteProfileSource.kyberStrength
        )
        for warning in warnings where await shouldWarn(warning.key) {
            warn(warning.message)
        }

        // The encode type has to be one the relay bounds metadata for; a type it does not
        // bound is a type it does not accept.
        guard RelayDiscoveryChecks.accepts(discovery, .mke) else {
            throw RelayIncompatibleError("""
                Relay \(hostUrl ?? "") does not accept MKE; it bounds metadata for \
                \(discovery.maxMetadataBytes.keys).
                """)
        }

        // Applied before pairing, since pairs are built with both. Neither has a local
        // default past this point: each end constructs its decoder from them, so a
        // disagreement is no pair at all rather than a degraded one.
        mteHelper.updatePairingInputs(sequenceWindow: discovery.sequenceWindow,
                                      timeWindow: UInt64(discovery.timeWindow),
                                      host: URL(string: hostUrl)?.host)
        logger.debug("Pairing windows: sequence \(discovery.sequenceWindow), time \(discovery.timeWindow)")

        applyTuning(discovery)
        await applyWarnings(discovery)

        logger.debug("""
            Relay reports buildVersion=\(discovery.buildVersion), \
            frameVersions=\(discovery.frameVersions), features=\(discovery.features)
            """)
    }

    func warn(_ message: String) {
        guard RelayWarnings.enabled else { return }
        logger.warning("\(message)")
    }

    /// Authenticates, adopts discovery, and stores the token before any pairing call.
    ///
    /// A token the relay refuses -- malformed, or past `tokenMaxAgeSeconds` -- is not an
    /// error: it answers with a NEW client id and says nothing. Every pair this session
    /// holds belongs to the old id and is now orphaned, so the pool is cleared rather than
    /// left to answer 470 pair_not_found on its first use.
    @discardableResult
    private func authenticate(presenting presented: Token?) async throws -> Token {
        let auth = try await PairingHelper.verifyRelayServer(
            hostUrl: hostUrl,
            currentClientId: presented?.text ?? "",
            httpClient: httpClient
        )
        if let presented, presented.clientIdHex != auth.token.clientIdHex {
            logger.info("The relay issued a new client id; the previous token was invalid or aged, so its pairs are discarded.")
            // Named under the id that owns them, which is the one being replaced. After this
            // the new id cannot refer to them.
            await handBackEveryPair(under: presented)
        }
        // Discovery first: the pairing windows and the host come from it, and the pair
        // call that follows is built with them.
        try await applyDiscovery(auth.discovery)
        await updateToken(auth.token)
        return auth.token
    }

    /// Every pair in a batch is minted with the same windows and host, because a pair
    /// built with different ones from its siblings fails to decode from its first frame --
    /// with nothing in the error to say it was the odd one out.
    private func makePairs(count: Int) throws -> [Pair] {
        try (0..<count).map { _ in
            try Pair(sequenceWindow: mteHelper.currentSequenceWindow(),
                     timeWindow: mteHelper.currentTimeWindow(),
                     host: URL(string: hostUrl)?.host)
        }
    }

    private func requireTokenValue(_ token: Token?) throws -> Token {
        guard let token else {
            throw "No relay session for \(hostUrl ?? "the relay"); authenticate first.".relayError
        }
        return token
    }

    private func updateToken(_ token: Token) async {
        await clientSessionState.updateToken(token)
    }

    private func clearClientId() async {
        await clientSessionState.clearClientId()
        do {
            try hostStorageHelper?.clearStoredClientId()
        } catch {
            logger.error("Unable to clear persisted relay host session: \(error.localizedDescription)")
        }
    }

    private func cancelServerSentEventStream(streamId: UUID, pairId: String) {
        continuationLock.lock()
        cancelledServerSentEventIds.insert(streamId)
        let stream = activeServerSentEventStreams[streamId]
        let continuation = pendingServerSentEventContinuations.removeValue(forKey: streamId)
        continuationLock.unlock()

        stream?.cancel()
        continuation?.resume(throwing: RelayClientError.operationCancelled)
    }

    private func storeServerSentEventSession(_ session: ActiveServerSentEventSession) {
        continuationLock.lock()
        defer { continuationLock.unlock() }

        activeServerSentEventSessions[session.streamId] = session
    }
    
}
