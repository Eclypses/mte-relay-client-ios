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
    /// The URL the caller asked for, which the response they receive carries.
    let callerURL: URL?
    /// The relay's advertised frame bound, which the response reader enforces.
    let maxFrameBytes: Int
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

/// Runs one freshness check at a time for a host, and lets callers that arrive during it wait
/// for that one rather than start their own.
///
/// The work runs in its own task, not the caller's: a keep-alive tick that renews the pool
/// restarts the keep-alive loop, which cancels the task the tick runs in, and a network call
/// made from a cancelled task fails at once. Every caller waiting on one run gets its error.
actor HostFreshnessGate {
    private var inFlight: Task<Error?, Never>?

    func run(_ work: @escaping @Sendable () async -> Error?) async -> Error? {
        if let inFlight {
            return await inFlight.value
        }
        let task = Task { await work() }
        inFlight = task
        let failure = await task.value
        inFlight = nil
        return failure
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

    /// When the relay last refreshed every pair: the pairing that made the pool, or the last
    /// keep-alive it accepted. A request refreshes only its own pair.
    ///
    /// On `ContinuousClock`, which keeps counting while the device sleeps -- the case this
    /// exists for. Uptime-based clocks stop in sleep and would say no time had passed.
    private var poolRefreshedAt: ContinuousClock.Instant?

    func markPoolRefreshed() {
        poolRefreshedAt = .now
    }

    func timeSincePoolRefresh() -> Duration? {
        poolRefreshedAt.map { $0.duration(to: .now) }
    }

    /// Test seam: makes the last refresh look `duration` older, as a long sleep would.
    func backdatePoolRefresh(by duration: Duration) {
        poolRefreshedAt = (poolRefreshedAt ?? .now).advanced(by: .zero - duration)
    }

    /// True the first time `key` is seen, false afterwards.
    func shouldWarn(_ key: String) -> Bool {
        warnedKeys.insert(key).inserted
    }
}


class Host: RelayStreamCompletionDelegate, RelayStreamDelegate, FileUploadResultDelegate, FileDownloadResultDelegate, RelayServerSentEventResultDelegate, MteHelperDelegate, @unchecked Sendable {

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
        noteRelayAnswered()
    }

    func pairRefillNeeded() {
        Task {
            await scheduleBackgroundPairRefillIfNeeded()
        }
    }
    
    // MARK: init
    convenience init(hostUrl: String,
                     relay: Relay,
                     httpClient: RelayHTTPClient,
                     settings: RelayHostSettings,
                     settingsAreCallerConfigured: Bool = false) async throws {
        self.init(unpairedHostUrl: hostUrl,
                  relay: relay,
                  httpClient: httpClient,
                  settings: settings,
                  settingsAreCallerConfigured: settingsAreCallerConfigured)
        _ = try await setUpPairs()
        await clientSessionState.markPoolRefreshed()
        startKeepAlive()
    }

    /// A host with no session and no keep-alive loop. The pairing initializer starts here; tests
    /// use it directly, because pairing reads the keychain, which an unsigned test bundle cannot.
    init(unpairedHostUrl hostUrl: String,
         relay: Relay,
         httpClient: RelayHTTPClient,
         settings: RelayHostSettings,
         settingsAreCallerConfigured: Bool = false) {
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
    }
    
    deinit {
        keepAlive.stop()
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

    /// The repeating task that tells the relay this host's pairs are still wanted, and the
    /// stopped state that ends it after a certificate refusal. Cancelled when the host goes away,
    /// and replaced rather than duplicated on a re-pair.
    private let keepAlive = HostKeepAliveControl()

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
    private let freshnessGate = HostFreshnessGate()
    private let settings: RelayHostSettings
    private let streamingRelayStatusHandler = StreamingRelayStatusHandler()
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
        try await ensureFresh()

        let plan: RelayStreamingPlan
        let tlsHandler: RelayTLSChallengeHandler?
        do {
            // Before a pair is reserved, so an identity that cannot load costs no pair.
            tlsHandler = try makeChallengeHandler()
            plan = try await requestBuilder.prepareStreamingRequest(
                origRequest: origRequest,
                pathnamePrefix: pathnamePrefix,
                unencryptedHeaders: unencryptedHeaders,
                token: try await requireToken(),
                mteHelper: mteHelper,
                discovery: try await requireDiscovery()
            )
        } catch {
            noteFailure(error)
            throw RelayClientError.from(error)
        }

        // Cancelling the caller's task ends this upload and frees its pair. The transfer runs
        // on URLSession callbacks rather than in the task, so without this a cancelled or
        // timed-out caller left the upload running to the end, holding its pair throughout.
        return try await withTaskCancellationHandler {
          try await withCheckedThrowingContinuation { continuation in
            storeUploadContinuation(continuation, for: uploadId)
            // A task cancelled before the handler was installed runs onCancel before there
            // is anything to cancel, so look once more now that there is.
            if Task.isCancelled {
                self.cancelUpload(uploadId: uploadId)
                return
            }
            Task {
                do {
                    try await self.startStreamingUpload(plan: plan, uploadId: uploadId, tlsHandler: tlsHandler)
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
                    self.noteFailure(error)
                    if let strandedPairId {
                        if Self.isStopKind(error) {
                            self.finalizeReservedStreamingPair(pairId: strandedPairId,
                                                               shouldReusePair: false,
                                                               requestReplacement: false)
                        } else {
                            _ = await self.replaceFailedPair(pairId: strandedPairId,
                                                              relayStatusCode: 0)
                        }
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
        } onCancel: {
            self.cancelUpload(uploadId: uploadId)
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
           let resolvedPairId = resolvedPairId,
           let refusal = repairCoordinator.refusal(in: response) {
            Task {
                let relayError = await self.recover(from: refusal, pairId: resolvedPairId) {
                    self.finalizeReservedStreamingPair(pairId: resolvedPairId, shouldReusePair: true)
                }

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

        noteOutcome(response: response, error: error)
        if let resolvedPairId {
            finalizeReservedStreamingPair(pairId: resolvedPairId,
                                          shouldReusePair: Self.leavesPairIntact(error),
                                          requestReplacement: !Self.isStopKind(error))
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

    func downloadFile(request: URLRequest,
                      downloadUrl: URL,
                      unencryptedHeaders: [String]?,
                      pathnamePrefix: String?,
                      downloadId providedDownloadId: UUID? = nil) async throws -> URLResponse {
        logger.info("\n\nStarting FileStream download")
        let downloadId = providedDownloadId ?? UUID()
        try await ensureFresh()
        let tlsHandler = try makeChallengeHandler()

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
        let discovery: Discovery
        do {
            discovery = try await requireDiscovery()
            preparedRequest = try await requestBuilder.prepareRequest(origRequest: request,
                                                                      pathnamePrefix: pathnamePrefix,
                                                                      unencryptedHeaders: unencryptedHeaders,
                                                                      token: try await requireToken(),
                                                                      mteHelper: mteHelper,
                                                                      bodyEncodingStrategy: .forceUnencoded,
                                                                      discovery: discovery)
        } catch {
            // The cause, as the upload path reports it. A blanket requestPreparationFailed
            // hid which header was invalid, or that the body was over the relay's cap.
            noteFailure(error)
            throw RelayClientError.from(error)
        }

        // As for uploads: a cancelled or timed-out caller ends the transfer and frees its pair.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                storeDownloadContinuation(continuation, for: downloadId)
                self.startStreamingDownload(preparedRequest: preparedRequest,
                                            callerURL: request.url,
                                            maxFrameBytes: discovery.maxFrameBytes,
                                            downloadUrl: downloadUrl,
                                            downloadId: downloadId,
                                            tlsHandler: tlsHandler)
                if Task.isCancelled { self.cancelDownload(downloadId: downloadId) }
            }
        } onCancel: {
            self.cancelDownload(downloadId: downloadId)
        }
    }

    func openServerSentEventStream(request: URLRequest,
                                   unencryptedHeaders: [String]?,
                                   pathnamePrefix: String?) async throws -> RelayServerSentEventOpenResult {
        let streamId = UUID()
        try await ensureFresh()
        let tlsHandler = try makeChallengeHandler()
        let session: ActiveServerSentEventSession
        do {
            session = try await reserveServerSentEventSession(request: request,
                                                              unencryptedHeaders: unencryptedHeaders,
                                                              pathnamePrefix: pathnamePrefix,
                                                              streamId: streamId)
        } catch {
            noteFailure(error)
            throw error
        }

        // Until it opens, cancelling the caller's task cancels the stream. Once open it is the
        // caller's to cancel by its stream id.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                storeServerSentEventContinuation(continuation, for: streamId)
                startServerSentEventStream(session: session, streamId: streamId, tlsHandler: tlsHandler)
                if Task.isCancelled { self.cancelServerSentEventStream(streamId: streamId) }
            }
        } onCancel: {
            self.cancelServerSentEventStream(streamId: streamId)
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
                    try await self.ensureFresh()
                    // A pass-through route is forwarded upstream without a frame, so there is
                    // nothing for the relay to decrypt and a framed request to it cannot work.
                    // Checked before a pair is reserved: taking one for a request that will not
                    // use it removes it from the pool for nothing. Discovery is only known once
                    // pairing has happened, which is why this is not the first thing done here.
                    // Decoded, and with any trailing slash, because the relay matches its
                    // routes against Go's r.URL.Path, which is both.
                    if try await self.requireDiscovery().isPassThrough(request.url?.path(percentEncoded: false) ?? "") {
                        try await self.sendPassThrough(request: request, streamId: streamId)
                        return
                    }
                    if let unencryptedHeaders, !unencryptedHeaders.isEmpty {
                        await self.warnAboutUnforwardedPlainHeaders(unencryptedHeaders)
                    }
                    let tlsHandler = try self.makeChallengeHandler()
                    let session = try await self.reserveServerSentEventSession(request: request,
                                                                               unencryptedHeaders: unencryptedHeaders,
                                                                               pathnamePrefix: pathnamePrefix,
                                                                               streamId: streamId)
                    self.startServerSentEventStream(session: session, streamId: streamId, tlsHandler: tlsHandler)
                } catch {
                    self.noteFailure(error)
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
        // `response` is the origin's, decoded from the RESPONSE frame. A relay refusal never gets
        // this far -- it is a non-2xx with an ERROR frame, handled in
        // relayServerSentEventCompleted -- so whatever status this carries is the caller's to
        // read, not a reason to touch the pair.
        noteRelayAnswered()

        // Deliver to the request() sink if present, else the shared delegate.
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

        // A refusal the relay generated: apply the recovery it names, then fail the call with
        // the outcome (.pairReplaced, .fullRepairSuccess, .relayStatus...). The pair is the
        // recovery's to settle, so it is not finalized below.
        if error != nil, !wasCancelled,
           let refusal = repairCoordinator.refusal(in: response),
           let resolvedPairId = pairId ?? removeServerSentEventSession(for: streamId)?.pairId {
            _ = removeServerSentEventSession(for: streamId) // still registered when pairId was given
            let sink = takeServerSentEventSink(for: streamId)
            let continuation = clearServerSentEventContinuation(for: streamId)
            Task {
                let relayError = await self.recover(from: refusal, pairId: resolvedPairId) {
                    self.finalizeServerSentEventSession(pairId: resolvedPairId, shouldReusePair: true)
                }
                if let sink {
                    sink.finish(throwing: relayError)
                } else if let continuation {
                    continuation.resume(throwing: relayError)
                } else {
                    self.relayServerSentEventDelegate?.relayServerSentEventDidFail(from: self.hostUrl,
                                                                                   streamId: streamId,
                                                                                   error: relayError)
                }
            }
            return
        }

        if !wasCancelled {
            noteOutcome(response: response, error: error)
        }
        if let sink = takeServerSentEventSink(for: streamId) {
            if let error, !wasCancelled {
                sink.finish(throwing: RelayClientError.from(error))
            } else {
                sink.finish()
            }
        } else {
            let continuation = clearServerSentEventContinuation(for: streamId)
            if !wasCancelled {
                if let error, continuation == nil {
                    // Opened, then failed. Reporting it as a completion handed the caller a
                    // truncated body as though it were the whole one.
                    relayServerSentEventDelegate?.relayServerSentEventDidFail(from: hostUrl,
                                                                              streamId: streamId,
                                                                              error: RelayClientError.from(error))
                } else if error == nil, let response {
                    relayServerSentEventDelegate?.relayServerSentEventDidComplete(from: hostUrl,
                                                                                  streamId: streamId,
                                                                                  response: response)
                }
            }

            if let continuation {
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
                                           shouldReusePair: Self.leavesPairIntact(error) && !wasCancelled,
                                           requestReplacement: !Self.isStopKind(error))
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
           let resolvedPairId = resolvedPairId,
           let refusal = repairCoordinator.refusal(in: response) {
            Task {
                let relayError = await self.recover(from: refusal, pairId: resolvedPairId) {
                    self.finalizeReservedStreamingPair(pairId: resolvedPairId, shouldReusePair: true)
                }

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

        noteOutcome(response: response, error: error)
        if let resolvedPairId {
            finalizeReservedStreamingPair(pairId: resolvedPairId,
                                          shouldReusePair: Self.leavesPairIntact(error),
                                          requestReplacement: !Self.isStopKind(error))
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

    /// Test seam for the conformance suite. Flips a byte of the session token's signature,
    /// which the relay verifies on every framed request, so the next one is refused 475
    /// invalid_token: as close as a test can get to a relay that no longer knows this client,
    /// and the same full-repair recovery.
    /// Test seams for the conformance suite: a long sleep, a token near its max age, and what
    /// the session holds, without waiting hours for either.
    func backdatePoolRefreshForTesting(by duration: Duration) async {
        await clientSessionState.backdatePoolRefresh(by: duration)
    }

    func forceTokenRefreshForTesting() async {
        await refreshTokenIfAging(force: true)
    }

    func sessionForTesting() async -> (token: Token?, pairIds: Set<String>) {
        (await currentToken(), Set(mteHelper.allPairIds()))
    }

    func corruptTokenForTesting() async {
        guard var raw = await currentToken()?.raw else { return }
        raw[raw.count - 1] ^= 0xFF
        if let token = try? Token(raw) {
            await clientSessionState.updateToken(token)
        }
    }

    /// Test seams for the unit tests: a session as auth would leave it, and the private paths the
    /// stop and identity rules live in.
    func installSessionForTesting(token: Token, discovery: Discovery, identityKey: String?) async throws {
        try await applyDiscovery(discovery)
        await clientSessionState.updateToken(token)
        await clientSessionState.markPoolRefreshed()
        keepAlive.recordTokenIdentity(identityKey)
    }

    var keepAliveForTesting: HostKeepAliveControl { keepAlive }

    func sendKeepAliveForTesting() async {
        await sendKeepAlive()
    }

    func performFullRepairForTesting(relayStatusCode: Int) async -> RelayClientError {
        await performFullRepair(relayStatusCode: relayStatusCode)
    }

    func scheduleReplacementPairRepairForTesting(pairId: String) -> Task<Void, Never>? {
        scheduleReplacementPairRepair(replacedPairId: pairId)
    }

    func scheduleBackgroundPairRefillForTesting() async {
        await scheduleBackgroundPairRefillIfNeeded()
    }

    func rePairHost() async throws {
        _ = mteHelper.discardAvailablePairs()
        // Handed back now rather than on the next tick, which a re-pair is about to restart:
        // they would otherwise sit on the relay, counted against maxPairsPerClient, until then.
        await flushDropList()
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
                // The relay answered auth and pair, so the origin is no longer stopped.
                self.startKeepAlive(clearingStop: true)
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
        } catch let error as RelayClientError where error.isTLSKind {
            // Authenticating again would be one more refused handshake.
            throw error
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
        await clientSessionState.markPoolRefreshed()
        rePairSucceeded = true
    }

    /// Ends one upload and discards its pair; its caller receives `.operationCancelled`.
    ///
    /// Safe at any point in the upload's life. Before it has started, the flag set here stops
    /// it starting; while it runs, the flag tells its late completion to stay quiet; after it
    /// finished there is no continuation left and nothing is done.
    func cancelUpload(uploadId: UUID) {
        continuationLock.lock()
        guard let continuation = pendingUploadContinuations.removeValue(forKey: uploadId) else {
            continuationLock.unlock()
            return
        }
        cancelledUploadIds.insert(uploadId)
        let upload = activeUploads.removeValue(forKey: uploadId)
        let pairId = activeUploadPairIds.removeValue(forKey: uploadId)
        continuationLock.unlock()

        upload?.cancel()
        continuation.resume(throwing: RelayClientError.operationCancelled)
        if let pairId {
            finalizeReservedStreamingPair(pairId: pairId, shouldReusePair: false)
        }
    }

    /// Ends one download, as ``cancelUpload(uploadId:)`` does an upload.
    func cancelDownload(downloadId: UUID) {
        continuationLock.lock()
        guard let continuation = pendingDownloadContinuations.removeValue(forKey: downloadId) else {
            continuationLock.unlock()
            return
        }
        cancelledDownloadIds.insert(downloadId)
        let download = activeDownloads.removeValue(forKey: downloadId)
        let pairId = activeDownloadPairIds.removeValue(forKey: downloadId)
        continuationLock.unlock()

        download?.cancel()
        continuation.resume(throwing: RelayClientError.operationCancelled)
        if let pairId {
            finalizeReservedStreamingPair(pairId: pairId, shouldReusePair: false)
        }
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
    private func startStreamingUpload(plan: RelayStreamingPlan,
                                      uploadId: UUID,
                                      tlsHandler: RelayTLSChallengeHandler?) async throws {
        let fileUpload = FileStreamUpload(hostUrl: hostUrl,
                                          mteHelper: mteHelper,
                                          uploadId: uploadId,
                                          httpClient: httpClient,
                                          tlsHandler: tlsHandler)
        fileUpload.relayStreamDelegate        = self
        fileUpload.relayStreamCompletionDelegate = self
        fileUpload.fileUploadResultDelegate   = self

        continuationLock.lock()
        // Cancelled before it started: its caller has already been answered, so the upload
        // must not run, and its pair -- reserved when the request frame was encoded -- goes.
        if cancelledUploadIds.remove(uploadId) != nil {
            continuationLock.unlock()
            finalizeReservedStreamingPair(pairId: plan.pairId.text, shouldReusePair: false)
            return
        }
        activeUploads[uploadId] = fileUpload
        activeUploadPairIds[uploadId] = plan.pairId.text
        continuationLock.unlock()

        try await fileUpload.uploadStream(plan: plan)
    }

    /// Creates a `FileStreamDownload`, wires delegates to `self`, stores it in
    /// `activeDownloads`, and starts chunked streaming download. Continuation
    /// lifecycle is managed by callers (`downloadFile` and retry flows).
    private func startStreamingDownload(preparedRequest: RelayPreparedRequest,
                                        callerURL: URL?,
                                        maxFrameBytes: Int,
                                        downloadUrl: URL,
                                        downloadId: UUID,
                                        tlsHandler: RelayTLSChallengeHandler?) {
        let fileDownload = FileStreamDownload(hostUrl: hostUrl,
                                              mteHelper: mteHelper,
                                              downloadId: downloadId,
                                              httpClient: httpClient,
                                              tlsHandler: tlsHandler)
        fileDownload.callerURL = callerURL
        fileDownload.maxFrameBytes = maxFrameBytes
        fileDownload.relayStreamCompletionDelegate = self
        fileDownload.fileDownloadResultDelegate = self

        continuationLock.lock()
        if cancelledDownloadIds.remove(downloadId) != nil {
            continuationLock.unlock()
            finalizeReservedStreamingPair(pairId: preparedRequest.pairId.text, shouldReusePair: false)
            return
        }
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
        noteRelayAnswered()
        guard let sink = takeServerSentEventSink(for: streamId) else { return }
        sink.yield(.response(httpResponse))
        if !data.isEmpty {
            sink.yield(.chunk(data))
        }
        sink.finish()
    }

    private func startServerSentEventStream(session: ActiveServerSentEventSession,
                                            streamId: UUID,
                                            tlsHandler: RelayTLSChallengeHandler?) {
        let stream = RelayServerSentEventStream(hostUrl: hostUrl,
                                                mteHelper: mteHelper,
                                                streamId: streamId,
                                                httpClient: httpClient,
                                                tlsHandler: tlsHandler)
        stream.resultDelegate = self
        stream.callerURL = session.callerURL
        // From discovery. Left at its 64 KiB default, a relay that advertised larger frames
        // -- which the spec allows -- had every response refused as oversized.
        stream.maxFrameBytes = session.maxFrameBytes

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
            case .statePersistenceFailed, .incompatibleRelay, .licenseCheckFailed,
                 .clientCertificateRefused, .clientIdentityUnavailable, .serverCertificateUntrusted:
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

        if case .success = await PairingHelper.keepAlive(hostUrl: hostUrl,
                                                         token: token,
                                                         drop: drop,
                                                         httpClient: httpClient) {
            mteHelper.acknowledgeDrops(drop)
        }
    }

    private func pairOnce() async throws -> HostStorageHelper {
        do {
            let identityKey = tlsIdentityKey
            let storageHelper = try await pairingCoordinator.setUpPairs(httpClient: httpClient,
                                                                        hostUrl: hostUrl,
                                                                        hostUrlB64: hostUrlB64,
                                                                        settings: settings,
                                                                        currentToken: await currentToken(),
                                                                        mteHelper: mteHelper,
                                                                        updateToken: { [weak self] token in
                                                                            await self?.updateToken(token, issuedUnder: identityKey)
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

    /// Starts the keep-alive loop, replacing any loop already running. Does nothing while the
    /// origin is stopped, unless `clearingStop` because the relay just answered a pairing.
    private func startKeepAlive(clearingStop: Bool = false) {
        keepAlive.start(clearingStop: clearingStop) { makeKeepAliveTask() }
    }

    private func makeKeepAliveTask() -> Task<Void, Never> {
        let interval = effectiveKeepAliveInterval
        return Task { [weak self] in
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
        keepAlive.stop()
    }

    /// Stop rule: a client certificate refusal or an untrusted server ends the keep-alive loop,
    /// and no refill, replacement or repair runs until a call gets an answer from the relay or
    /// the identity changes. The app's own next call is still tried. A control plane failure
    /// the relay answered with a status is such an answer.
    func noteFailure(_ error: Error?) {
        if Self.isStopKind(error) {
            if keepAlive.noteStopKind() {
                logger.warning("\(self.hostUrl ?? "The relay") refused this client's certificate or is not trusted; stopping background traffic to it.")
            }
        } else if (error as? RelayStringError)?.answeredStatus != nil {
            noteRelayAnswered()
        }
    }

    /// A call got an HTTP answer from the relay other than a 484 certificate refusal, which
    /// ends the stopped state and starts the keep-alive loop again.
    func noteRelayAnswered() {
        keepAlive.noteRelayAnswered { makeKeepAliveTask() }
    }

    /// Stops on a stop kind, or leaves the stopped state when the call completed. A failure after
    /// a response, such as a stream that opened before the stop and dropped after it, clears nothing.
    func noteOutcome(response: URLResponse?, error: Error?) {
        if Self.isStopKind(error) {
            noteFailure(error)
        } else if error == nil, response is HTTPURLResponse {
            noteRelayAnswered()
        }
    }

    static func isStopKind(_ error: Error?) -> Bool {
        (error as? RelayClientError)?.isStopKind ?? false
    }

    /// A new client identity is in force. A token issued under another identity, or an unknown
    /// one, is replaced before this host's next call or keep-alive, so the relay never answers
    /// 475 for it. Ends the stopped state.
    func identityChanged(_ newKey: String?) {
        keepAlive.identityChanged(to: newKey) { makeKeepAliveTask() }
    }

    /// Drops the token and the pairs, then authenticates and pairs under the new identity. The
    /// old pairs are not handed back: the token that names them is bound to the old identity.
    private func repairForNewIdentity() async -> Error? {
        guard keepAlive.beginIdentityRepair() else { return nil }
        defer { keepAlive.endIdentityRepair() }
        logger.info("A new client identity is set; replacing the client id and pairs for \(self.hostUrl ?? "the relay").")
        stopKeepAlive()
        mteHelper.discardAllPairs()
        mteHelper.acknowledgeDrops(mteHelper.pendingDropIds(limit: Int.max))
        await clearClientId()
        do {
            try await rePairHost()
            return nil
        } catch {
            keepAlive.markIdentityRepairPending()
            logger.error("Could not pair under the new client identity: \(error.localizedDescription)")
            return error
        }
    }

    /// The challenge handler for one relayed call or operation; nil without TLS options.
    private func makeChallengeHandler() throws -> RelayTLSChallengeHandler? {
        try (httpClient as? URLSessionRelayHTTPClient)?.makeChallengeHandler()
    }

    private func sendKeepAlive() async {
        // A tick that fires after the device slept through the relay's session timeout must
        // not count as a refresh: the relay has reaped these pairs, and a keep-alive it
        // accepts would hide that until each pair failed a request. Renewing restarts this
        // loop, so a renewed tick ends here.
        let renewing = await poolOutlivedRelaySession()
        do {
            try await ensureFresh()
        } catch {
            noteFailure(error)
            return
        }
        guard !renewing, !Task.isCancelled else { return }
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
        switch await PairingHelper.keepAlive(hostUrl: hostUrl,
                                             token: token,
                                             drop: drop,
                                             httpClient: httpClient) {
        case .success:
            // Only what was sent. A discard made while this call was in flight is still owed,
            // and clearing the whole list would lose it with nothing left to name it.
            mteHelper.acknowledgeDrops(drop)
            await clientSessionState.markPoolRefreshed()
        case .failure(let error):
            noteFailure(error)
        }
    }

    // MARK: Freshness

    /// Brings the pool and token up to date before a request uses them.
    ///
    /// Three conditions, all rare and all invisible until they fail a request: a new client
    /// identity the token was not issued under, a pool the relay has expired because the device
    /// slept past its session timeout, and a token near its `tokenMaxAgeSeconds`. Checked cheaply
    /// first, so an ordinary request pays three reads.
    ///
    /// Throws a client certificate or trust failure, and any failure that left no token, since
    /// the call cannot go on without one. Other failures are logged and the call goes ahead.
    func ensureFresh() async throws {
        let identity = keepAlive.needsIdentityRepair
        let stale = await poolOutlivedRelaySession()
        let aging = await tokenNeedsRefresh()
        guard identity || stale || aging else { return }
        let failure = await freshnessGate.run { [weak self] in
            guard let self else { return nil }
            if self.keepAlive.needsIdentityRepair {
                return await self.repairForNewIdentity()
            }
            if await self.poolOutlivedRelaySession() {
                return await self.renewStalePool()
            }
            return await self.refreshTokenIfAging()
        }
        guard let failure else { return }
        noteFailure(failure)
        let sessionGone = await currentToken() == nil
        if (failure as? RelayClientError)?.isTLSKind == true || sessionGone {
            throw RelayClientError.from(failure)
        }
    }

    /// Whether the relay can have reaped this pool: longer than its `sessionTimeoutSeconds`
    /// since anything refreshed every pair. Keep-alives run at a third of that, so while the
    /// app runs this never trips; after a long sleep every pair would answer 470 once.
    private func poolOutlivedRelaySession() async -> Bool {
        guard let timeout = await currentDiscovery()?.intMember("sessionTimeoutSeconds"),
              timeout > 0,
              let elapsed = await clientSessionState.timeSincePoolRefresh() else {
            return false
        }
        return elapsed > .seconds(timeout)
    }

    /// Replaces an expired pool under the same client id, handing the old pairs back.
    private func renewStalePool() async -> Error? {
        logger.info("No refresh reached the relay within its session timeout; replacing the pool.")
        do {
            try await rePairHost()
            return nil
        } catch {
            logger.error("Could not replace the pool after the relay's session timeout: \(error.localizedDescription)")
            return error
        }
    }

    private func tokenNeedsRefresh() async -> Bool {
        guard let token = await currentToken(),
              let maxAge = await currentDiscovery()?.tokenMaxAgeSeconds,
              maxAge > 0 else {
            return false
        }
        return token.needsRefresh(maxAgeSeconds: UInt64(maxAge))
    }

    /// Section 10: refresh the token before `tokenMaxAgeSeconds` by calling auth with it.
    ///
    /// Max age is checked at pairing and keep-alive, never on requests, so a token that ages
    /// out breaks the next keep-alive and every pairing after it. The relay answers with the
    /// same client id and a new issued-at, and the pool carries on. If it issues a new id
    /// instead, the old pool has already been handed back under the old one, and a new pool is
    /// paired. Best effort: a failure is retried on the next request or tick.
    @discardableResult
    private func refreshTokenIfAging(force: Bool = false) async -> Error? {
        let due = await tokenNeedsRefresh()
        guard force || due, let token = await currentToken() else { return nil }
        do {
            let refreshed = try await authenticate(presenting: token)
            if refreshed.clientIdHex != token.clientIdHex {
                try await rePairHost()
            } else {
                persistHostSession()
                logger.info("Refreshed the relay token.")
            }
            return nil
        } catch {
            logger.error("Token refresh failed; will retry: \(error.localizedDescription)")
            return error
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

        if case .success = await PairingHelper.keepAlive(hostUrl: hostUrl,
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
        } catch let error as RelayClientError where error.isTLSKind {
            return error
        } catch {
            // The relay refused the replacement pair itself. 475 invalid_client_id means it no
            // longer knows this client, so no pair will ever be accepted until a full repair
            // authenticates again; without this the pool drained one pair at a time.
            if let code = parsedRelayStatusCode(from: error),
               pairingRefusalAction(code: code, error: error) == .fullRepair {
                return await performFullRepair(relayStatusCode: code)
            }
            return .pairReplaceFailed(relayStatusCode)
        }
    }

    /// The registry action behind a refused pairing call. PairingHelper reports a refusal as
    /// "... Error Code: 475. Error Message: 475 invalid_client_id: ...", so the reason is read
    /// back from the message; without one, the code's default decides.
    private func pairingRefusalAction(code: Int, error: Error) -> RelayAction? {
        let description = error.localizedDescription
        if let marker = description.range(of: "Error Message: \(code) ") {
            let reason = description[marker.upperBound...].prefix { $0.isLetter || $0 == "_" }
            if !reason.isEmpty {
                return RelayRegistry.action(code: code, reason: String(reason))
            }
        }
        return RelayRegistry.defaultAction(for: code)
    }

    /// Applies the recovery a relay refusal names and returns the error the caller receives:
    /// .pairReplaced or .fullRepairSuccess when the next request can go ahead, otherwise the
    /// relay's code with its registry reason, so 481 body_too_large reads as the relay's limit
    /// and not a proxy's 413. The current request is never resent.
    private func recover(from refusal: RelayRefusal,
                         pairId: String,
                         releasePair: @escaping @Sendable () -> Void) async -> RelayClientError {
        // The relay answered; only a 484 certificate refusal keeps the origin stopped.
        if RelayClientError.certificateRefusal(code: refusal.code, reason: refusal.reason, serverMessage: nil) == nil {
            noteRelayAnswered()
        }
        let outcome = await streamingRelayStatusHandler.handle(
            context: StreamingRelayStatusContext(statusCode: refusal.code,
                                                disposition: refusal.disposition,
                                                message: refusal.reason),
            replacePair: { code in
                await self.replaceFailedPair(pairId: pairId, relayStatusCode: code)
            },
            performFullRepair: { code in
                self.mteHelper.discardPair(pairId: pairId)
                return await self.performFullRepair(relayStatusCode: code)
            },
            releasePair: releasePair
        )
        noteFailure(outcome)
        return outcome
    }

    /// Whether a failed operation leaves its pair usable. A rejection that did not come from the
    /// relay as a refusal (a proxy's 413, a plain 502) never reached a decoder, so the pair is
    /// intact; anything else may have advanced MTE state on one side only.
    static func leavesPairIntact(_ error: Error?) -> Bool {
        guard let error else { return true }
        if case .relayRejectedRequest = error as? RelayClientError { return true }
        return false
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
        } catch let error as RelayClientError where error.isTLSKind {
            return error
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

    private func reserveServerSentEventSession(request: URLRequest,
                                               unencryptedHeaders: [String]?,
                                               pathnamePrefix: String?,
                                               streamId: UUID) async throws -> ActiveServerSentEventSession {
        let discovery = try await requireDiscovery()
        let preparedRequest = try await requestBuilder.prepareRequest(origRequest: request,
                                                                      pathnamePrefix: pathnamePrefix,
                                                                      unencryptedHeaders: unencryptedHeaders,
                                                                      token: try await requireToken(),
                                                                      mteHelper: mteHelper,
                                                                      bodyEncodingStrategy: .detectFromRequestBody,
                                                                      discovery: discovery)

        let session = ActiveServerSentEventSession(streamId: streamId,
                                                   pairId: preparedRequest.pairId.text,
                                                   preparedRequest: preparedRequest,
                                                   callerURL: request.url,
                                                   maxFrameBytes: discovery.maxFrameBytes,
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
                                                shouldReusePair: Bool,
                                                requestReplacement: Bool = true) {
        let finalizer = ServerSentEventPairFinalizer(releasePair: { [weak self] pairId in
            self?.releaseServerSentEventSession(pairId: pairId, persistStates: false)
        }, discardPair: { [weak self] pairId in
            self?.mteHelper.discardPair(pairId: pairId)
        }, persistStates: { [weak self] in
            self?.persistHostSession()
        }, scheduleRepair: { [weak self] pairId in
            _ = self?.scheduleReplacementPairRepair(replacedPairId: pairId)
        })

        finalizer.finalize(pairId: pairId, shouldReusePair: shouldReusePair, requestReplacement: requestReplacement)
    }

    private func finalizeReservedStreamingPair(pairId: String,
                                               shouldReusePair: Bool,
                                               requestReplacement: Bool = true) {
        let finalizer = ReservedPairFinalizer(releasePair: { [weak self] pairId in
            self?.mteHelper.releasePair(pairId: pairId,
                                        discardIfPoolIsAtCapacity: true)
        }, discardPair: { [weak self] pairId in
            self?.mteHelper.discardPair(pairId: pairId)
        }, persistStates: { [weak self] in
            self?.persistHostSession()
        }, scheduleRepair: { [weak self] pairId in
            _ = self?.scheduleReplacementPairRepair(replacedPairId: pairId)
        })

        finalizer.finalize(pairId: pairId, shouldReusePair: shouldReusePair, requestReplacement: requestReplacement)
    }

    /// Pairs one replacement in the background; returns its task, or nil when none is due.
    @discardableResult
    private func scheduleReplacementPairRepair(replacedPairId pairId: String) -> Task<Void, Never>? {
        guard !keepAlive.isStopped, !keepAlive.needsIdentityRepair,
              mteHelper.pairPoolInventory().availableCount < settings.minPairs else {
            return nil
        }

        guard markReplacementPairRepairStarted(pairId: pairId) else {
            return nil
        }

        return Task {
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
                self.noteFailure(error)
                self.logger.error("Unable to repair replacement pair after terminal stream event: \(error.localizedDescription)")
            }
        }
    }

    private func scheduleBackgroundPairRefillIfNeeded() async {
        guard !keepAlive.isStopped, !keepAlive.needsIdentityRepair,
              await pairRefillState.beginIfNeeded() else {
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
            noteFailure(error)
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

    /// The session token every request and pairing call is built with, authenticating first if
    /// there is none.
    ///
    /// The session is gone only after a full repair that could not reach the relay: the repair
    /// had already handed back the pool and cleared the client id. Without this, every later
    /// request failed with "No relay session" until the app called `rePairwithRelayServer` or
    /// restarted. Now the next request authenticates, pairs one pair for itself and goes
    /// through, and the pool refills behind it -- the browser client's rule. Concurrent
    /// requests share one authentication, so the relay issues one client id, not one each.
    private func requireToken() async throws -> Token {
        if let token = await clientSessionState.currentToken() {
            return token
        }
        let failure = await freshnessGate.run { [weak self] in
            guard let self, await self.clientSessionState.currentToken() == nil else { return nil }
            self.logger.info("No relay session (an earlier repair could not reach the relay); authenticating again.")
            do {
                _ = try await self.authenticate(presenting: nil)
                await self.clientSessionState.markPoolRefreshed()
                self.persistHostSession()
                self.startKeepAlive()
                return nil
            } catch {
                return error
            }
        }
        if let token = await clientSessionState.currentToken() {
            return token
        }
        if let failure {
            // A refused certificate or an untrusted relay stops background traffic, as in ensureFresh.
            noteFailure(failure)
            throw failure
        }
        throw "No relay session for \(hostUrl ?? "the relay"); authenticate first.".relayError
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
        let identityKey = tlsIdentityKey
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
        await updateToken(auth.token, issuedUnder: identityKey)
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

    /// Stores a token with the key of the identity in force when its auth started. A rotation that
    /// lands while auth is in flight then reads as a change, and the token is repaired, not kept.
    private func updateToken(_ token: Token, issuedUnder identityKey: String?) async {
        await clientSessionState.updateToken(token)
        keepAlive.recordTokenIdentity(identityKey)
    }

    /// The key of the client identity in force now, or nil without TLS options or while unknown.
    private var tlsIdentityKey: String? {
        (httpClient as? RelayTLSIdentityKeyed)?.tlsIdentityKey
    }

    private func clearClientId() async {
        await clientSessionState.clearClientId()
        keepAlive.recordTokenIdentity(nil)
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
