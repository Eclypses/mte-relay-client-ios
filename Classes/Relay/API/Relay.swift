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
import os
import Mte
import RelayWire
#if canImport(UIKit)
import UIKit
#endif

/// A single event in a relay response stream. Every response — an ordinary buffered
/// reply or a long-lived event stream — is delivered as `.response` (once, when the
/// status/headers are known) followed by zero or more `.chunk` values as decrypted body
/// bytes arrive. Normal completion is the stream finishing; failure throws.
public enum RelayResponseEvent: @unchecked Sendable {
    case response(HTTPURLResponse)
    case chunk(Data)
}

public class Relay: ObservableObject, RelayStreamDelegate, RelayStreamCompletionDelegate, RelayStreamResponseDelegate, RelayServerSentEventDelegate {
    
    // MARK: Class Variables
    
    private let logger = PackageLogger.makeLogger(for: Relay.self)
    public var relayStreamDelegate: RelayStreamDelegate? // This delegate variable cannot be 'weak' or we lose the reference before we are finished with it.
    public weak var relayStreamCompletionDelegate: RelayStreamCompletionDelegate?
    public weak var relayStreamResponseDelegate: RelayStreamResponseDelegate?
    public weak var relayServerSentEventDelegate: RelayServerSentEventDelegate?
    private let httpClient: RelayHTTPClient
    private let hostRegistry = HostSessionRegistry()
    private let settingsStore = RelayHostSettingsStore()
    
    // MARK: Callbacks
    // Receives fileStream Responses
    public func relayStreamResponse(from relayServerUrl: String, data: Data?, response: URLResponse?, error: (any Error)?) {
        if let error = error, String(describing: error) != "" {
            logger.error("RelayStreamResponse Error: \(String(describing: error))")
        }
        relayStreamResponseDelegate?.relayStreamResponse(from: relayServerUrl, data: data, response: response, error: error)
    }
    
    // Called periodically to return stream upload/download completion percentage values
    public func streamCompletionPercentage(from relayServerUrl: String, bytesCompleted: Double, totalBytes: Double) {
        self.relayStreamCompletionDelegate?.streamCompletionPercentage(from: relayServerUrl, bytesCompleted: bytesCompleted, totalBytes: totalBytes)
    }
    
    // Used to call back into app to retrieve file for upload
    public func getRequestBodyStream(outputStream: OutputStream) {
        relayStreamDelegate?.getRequestBodyStream(outputStream: outputStream)
    }

    public func relayServerSentEventDidReceiveResponse(from relayServerUrl: String, streamId: UUID, response: URLResponse) {
        relayServerSentEventDelegate?.relayServerSentEventDidReceiveResponse(from: relayServerUrl,
                                                                             streamId: streamId,
                                                                             response: response)
    }

    public func relayServerSentEventDidReceiveData(from relayServerUrl: String, streamId: UUID, data: Data) {
        relayServerSentEventDelegate?.relayServerSentEventDidReceiveData(from: relayServerUrl,
                                                                         streamId: streamId,
                                                                         data: data)
    }

    public func relayServerSentEventDidComplete(from relayServerUrl: String, streamId: UUID, response: URLResponse?) {
        relayServerSentEventDelegate?.relayServerSentEventDidComplete(from: relayServerUrl,
                                                                      streamId: streamId,
                                                                      response: response)
    }

    public func relayServerSentEventDidFail(from relayServerUrl: String, streamId: UUID, error: RelayClientError) {
        relayServerSentEventDelegate?.relayServerSentEventDidFail(from: relayServerUrl,
                                                                  streamId: streamId,
                                                                  error: error)
    }
    
    // MARK: init
    public init(httpClient: RelayHTTPClient = URLSessionRelayHTTPClient()) async throws {
        self.httpClient = httpClient
        
        // Delegated so there is one licence call in the library rather than one per entry
        // point. A path reaching MTE without it produces probe=error and a profile that
        // matches no relay, with a message blaming the relay's configuration.
        do {
            try MteLicense.require()
        } catch {
            logger.error("License Check failed.")
            throw RelayClientError.licenseCheckFailed
        }
        logger.info("Using iOS Relay Version \(Settings.relayVersion) and MTE Version \(MteBase.getVersion())")
    }
    
    // MARK: Public Functions
    /// The unified request core.
    /// Sends `request` through the relay and streams the
    /// response back as `RelayResponseEvent`s: `.response` once the status/headers are known,
    /// then `.chunk` for each decrypted body segment as it arrives. Works for any HTTP method
    /// (with or without a body) and for both ordinary replies and long-lived event streams.
    ///
    /// Recovery is handled at stream open: if the relay signals a pairing desync the pool is
    /// healed in the background and the stream fails with a retryable error (e.g. `.pairReplaced`
    /// / `.fullRepairSuccess`) — the request is not transparently resent.
    /// - Parameter unencryptedHeaders: Header names to leave UNENCRYPTED on the hop to
    ///   the relay, so infrastructure between the two can read them. Everything else is
    ///   encrypted. Pass `nil` (the default) to encrypt every header. Naming a header
    ///   here exposes its value — do not list `Authorization` or anything the origin
    ///   treats as a secret.
    public func request(with request: URLRequest,
                        unencryptedHeaders: [String]? = nil,
                        pathnamePrefix: String? = nil) -> AsyncThrowingStream<RelayResponseEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    // Validate before auth, pairing or a pair reservation, so a malformed
                    // list costs nothing and reports itself rather than the pairing.
                    _ = try RelayHeaderPolicy.resolve(unencryptedHeaders)
                    guard let host = try await retrieveHost(origRequest: request, pathnamePrefix: pathnamePrefix) else {
                        logger.error("Unable to retrieve Relay Server URL from request")
                        throw RelayClientError.hostResolutionFailed
                    }
                    for try await event in host.requestStream(request: request,
                                                              unencryptedHeaders: unencryptedHeaders,
                                                              pathnamePrefix: pathnamePrefix) {
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: RelayClientError.from(error))
                }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    /// Buffered convenience over `request(with:)`: accumulates every chunk and resolves once,
    /// when the stream completes. A single-shot reply is just a stream that finishes quickly.
    /// - Parameter unencryptedHeaders: Header names to leave UNENCRYPTED on the hop to
    ///   the relay, so infrastructure between the two can read them. Everything else is
    ///   encrypted. Pass `nil` (the default) to encrypt every header. Naming a header
    ///   here exposes its value — do not list `Authorization` or anything the origin
    ///   treats as a secret.
    public func dataTask(with request: URLRequest,
                         unencryptedHeaders: [String]? = nil,
                         pathnamePrefix: String? = nil) async throws -> (Data, URLResponse) {
        // Validate before auth, pairing or a pair reservation.
        _ = try RelayHeaderPolicy.resolve(unencryptedHeaders)
        var body = Data()
        var response: HTTPURLResponse?
        for try await event in self.request(with: request,
                                            unencryptedHeaders: unencryptedHeaders,
                                            pathnamePrefix: pathnamePrefix) {
            switch event {
            case .response(let httpResponse):
                response = httpResponse
            case .chunk(let data):
                body.append(data)
            }
        }
        guard let response else {
            throw RelayClientError.invalidRelayResponse
        }
        return (body, response)
    }

    /// Uploads a file using true chunked streaming — the file is never loaded
    /// into memory.  Bytes are read from `relayStreamDelegate`, encrypted
    /// chunk-by-chunk with MKE streaming encrypt, and sent using a binary frame
    /// transport.
    ///
    /// Progress is reported incrementally through `relayStreamCompletionDelegate`
    /// as the upload proceeds.
    ///
    /// - Parameters:
    ///   - request: The outbound `URLRequest`.  Must include a positive
    ///     `Content-Length` header specifying the unencrypted file size.
    ///   - unencryptedHeaders: Header names to leave UNENCRYPTED on the hop to the
    ///     relay, where infrastructure between the two can read them. Everything
    ///     else is encrypted. Pass `nil` (the default) to encrypt every header.
    ///     Naming a header here exposes its value — do not list `Authorization`
    ///     or anything else the origin treats as a secret.
    ///   - pathnamePrefix: Optional path prefix used when locating the relay
    ///     proxy endpoint.
    /// - Returns: The decoded response `Data` and `URLResponse` from the server.
    @discardableResult
    public func uploadFileStream(request: URLRequest,
                                 unencryptedHeaders: [String]? = nil,
                                 pathnamePrefix: String? = nil) async throws -> (Data, URLResponse) {
        // Validate before auth, pairing or a pair reservation.
        _ = try RelayHeaderPolicy.resolve(unencryptedHeaders)
        guard let host = try await retrieveHost(origRequest: request, pathnamePrefix: pathnamePrefix) else {
            throw RelayClientError.hostResolutionFailed
        }
        return try await host.uploadFileStream(origRequest: request,
                                               unencryptedHeaders: unencryptedHeaders,
                                               pathnamePrefix: pathnamePrefix)
    }

    @discardableResult
    /// - Parameter unencryptedHeaders: Header names to leave UNENCRYPTED on the hop to
    ///   the relay, so infrastructure between the two can read them. Everything else is
    ///   encrypted. Pass `nil` (the default) to encrypt every header. Naming a header
    ///   here exposes its value — do not list `Authorization` or anything the origin
    ///   treats as a secret.
    public func downloadFile(with request: URLRequest,
                             to destinationURL: URL,
                             unencryptedHeaders: [String]? = nil,
                             pathnamePrefix: String? = nil,
                             timeout: TimeInterval? = nil) async throws -> URLResponse {
        // Validate before auth, pairing or a pair reservation.
        _ = try RelayHeaderPolicy.resolve(unencryptedHeaders)
        try validateTimeout(timeout)
        guard let host = try await retrieveHost(origRequest: request, pathnamePrefix: pathnamePrefix) else {
            throw RelayClientError.hostResolutionFailed
        }
        return try await runWithOptionalTimeout(timeout) {
            try await host.downloadFile(request: request,
                                        downloadUrl: destinationURL,
                                        unencryptedHeaders: unencryptedHeaders,
                                        pathnamePrefix: pathnamePrefix)
        }
    }

    @discardableResult
    /// - Parameter unencryptedHeaders: Header names to leave UNENCRYPTED on the hop to
    ///   the relay, so infrastructure between the two can read them. Everything else is
    ///   encrypted. Pass `nil` (the default) to encrypt every header. Naming a header
    ///   here exposes its value — do not list `Authorization` or anything the origin
    ///   treats as a secret.
    public func openServerSentEventStream(with request: URLRequest,
                                          unencryptedHeaders: [String]? = nil,
                                          pathnamePrefix: String? = nil,
                                          timeout: TimeInterval? = nil) async throws -> RelayServerSentEventOpenResult {
        // Validate before auth, pairing or a pair reservation.
        _ = try RelayHeaderPolicy.resolve(unencryptedHeaders)
        try validateTimeout(timeout)
        guard let host = try await retrieveHost(origRequest: request, pathnamePrefix: pathnamePrefix) else {
            throw RelayClientError.hostResolutionFailed
        }
        return try await runWithOptionalTimeout(timeout) {
            try await host.openServerSentEventStream(request: request,
                                                     unencryptedHeaders: unencryptedHeaders,
                                                     pathnamePrefix: pathnamePrefix)
        }
    }

    /// Sets, replaces or removes the client certificate this relay presents.
    ///
    /// New connections use the new identity; requests in flight, open event streams and
    /// transfers finish on their own connections. Each relay host whose session was issued
    /// under another identity pairs again before its next request, so no request fails for the
    /// change. Passing the identity already in force does nothing.
    ///
    /// iOS may resume an earlier TLS session to the same server instead of a full handshake. A
    /// resumed connection carries the identity of the session it resumes, so the new identity
    /// takes effect at the next full handshake.
    ///
    /// - Throws: ``RelayClientError/invalidConfiguration(_:)`` when this relay was not built with
    ///   ``URLSessionRelayHTTPClient/init(configuration:tls:)``.
    public func setClientIdentity(_ identity: RelayClientIdentity?) async throws {
        guard let tls = (httpClient as? URLSessionRelayHTTPClient)?.tls else {
            throw RelayClientError.invalidConfiguration(
                "setClientIdentity needs a Relay built with URLSessionRelayHTTPClient(configuration:tls:).")
        }
        guard tls.setIdentity(identity) else { return }
        let key = tls.identityKey()
        for host in await hostRegistry.allHosts() {
            host.identityChanged(key)
        }
    }

    public func cancelServerSentEventStream(relayServerUrlString: String,
                                            streamId: UUID,
                                            pathnamePrefix: String? = nil) async throws {
        let serverUrlPath = try buildHostUrl(serverUrl: relayServerUrlString, pathnamePrefix: pathnamePrefix)
        guard let host = await hostRegistry.existingHost(for: serverUrlPath) else {
            return
        }
        host.cancelServerSentEventStream(streamId: streamId)
    }
    
    /// Forces a full re-pair with the relay. Deprecated: see the overload with `pathnamePrefix`.
    @available(*, deprecated, message: "The library repairs itself, including after a repair that could not reach the relay; nothing needs to call this. It will be removed in a future major version.")
    public func rePairwithRelayServer(relayServerUrlString: String) async throws {
        try await rePair(relayServerUrlString: relayServerUrlString, pathnamePrefix: nil)
    }
    
    /// Forces a full re-pair with the relay.
    ///
    /// Deprecated in 5.4.0. The library replaces a pair the relay cannot decode with, repairs a
    /// session the relay has forgotten, and when a repair cannot reach the relay, the next
    /// request authenticates and pairs again. It still works.
    @available(*, deprecated, message: "The library repairs itself, including after a repair that could not reach the relay; nothing needs to call this. It will be removed in a future major version.")
    public func rePairwithRelayServer(relayServerUrlString: String, pathnamePrefix: String?) async throws {
        try await rePair(relayServerUrlString: relayServerUrlString, pathnamePrefix: pathnamePrefix)
    }

    func rePair(relayServerUrlString: String, pathnamePrefix: String?) async throws {
        let serverUrlPath = try buildHostUrl(serverUrl: relayServerUrlString, pathnamePrefix: pathnamePrefix)
        if let host = await hostRegistry.existingHost(for: serverUrlPath) {
            try await host.rePairHost()
        } else {
            _ = try await instantiateHost(hostStr: serverUrlPath)
        }
    }

    /// Test seam for the conformance suite; see `Host.corruptTokenForTesting`. Internal, so
    /// only a `@testable import` reaches it.
    func corruptSessionTokenForTesting(relayServerUrlString: String) async throws {
        let serverUrlPath = try buildHostUrl(serverUrl: relayServerUrlString, pathnamePrefix: nil)
        await hostRegistry.existingHost(for: serverUrlPath)?.corruptTokenForTesting()
    }

    /// Test seams for the conformance suite; see `Host`. Internal, so only a `@testable import`
    /// reaches them.
    func backdatePoolRefreshForTesting(relayServerUrlString: String, by duration: Duration) async throws {
        let key = try buildHostUrl(serverUrl: relayServerUrlString, pathnamePrefix: nil)
        await hostRegistry.existingHost(for: key)?.backdatePoolRefreshForTesting(by: duration)
    }

    func forceTokenRefreshForTesting(relayServerUrlString: String) async throws {
        let key = try buildHostUrl(serverUrl: relayServerUrlString, pathnamePrefix: nil)
        await hostRegistry.existingHost(for: key)?.forceTokenRefreshForTesting()
    }

    func sessionForTesting(relayServerUrlString: String) async throws -> (token: Token?, pairIds: Set<String>)? {
        let key = try buildHostUrl(serverUrl: relayServerUrlString, pathnamePrefix: nil)
        return await hostRegistry.existingHost(for: key)?.sessionForTesting()
    }

    /// Test seam for the unit tests: registers a host built without pairing.
    func registerHostForTesting(_ host: Host, for key: String) async {
        await hostRegistry.replaceHost(for: key, host: host)
    }

    public func cancelStreamingOperations(relayServerUrlString: String,
                                          pathnamePrefix: String? = nil) async throws {
        let serverUrlPath = try buildHostUrl(serverUrl: relayServerUrlString, pathnamePrefix: pathnamePrefix)
        guard let host = await hostRegistry.existingHost(for: serverUrlPath) else {
            return
        }
        host.cancelAllStreamingOperations()
    }

    public func relaySettings(serverUrl: String,
                              pathnamePrefix: String? = nil) async throws -> RelayHostSettings {
        let updatedServerUrl = try buildHostUrl(serverUrl: serverUrl, pathnamePrefix: pathnamePrefix)
        return await settingsStore.settings(for: updatedServerUrl)
    }

    public func adjustRelaySettings(serverUrl: String,
                                    settings: RelayHostSettings) async throws {
        try await adjustRelaySettings(serverUrl: serverUrl,
                                      pathnamePrefix: nil,
                                      settings: settings)
    }
    
    public func adjustRelaySettings(serverUrl: String,
                                    pathnamePrefix: String?,
                                    settings: RelayHostSettings) async throws {
        let updatedServerUrl = try buildHostUrl(serverUrl: serverUrl, pathnamePrefix: pathnamePrefix)
        let validatedSettings = try validateHostSettings(settings)
        let currentSettings = await settingsStore.settings(for: updatedServerUrl)

        guard validatedSettings != currentSettings else {
            logger.info("\nNo Relay Settings were changed based on arguments and existing RelaySettings")
            return
        }

        await settingsStore.updateSettings(validatedSettings, for: updatedServerUrl)
        // The new host pairs its pool, under the new settings, as it starts. A re-pair after
        // it paired a second batch: two Kyber exchanges and twice the pairs for one change.
        _ = try await recreateHost(hostStr: updatedServerUrl)
        logger.info("\nRelay settings adjusted for \(updatedServerUrl) and Relay was Re-Paired")
    }
    
    // MARK: Public static functions
    public static func enableFileLogging(_ enabled: Bool) {
        PackageLogger.loggingEnabled = enabled
    }

    public static func readLogFile() throws -> String? {
        guard let url = PackageLogger.logFileURL else { return nil }
        var contents: String = ""
        do {
            contents = try String(contentsOf: url)
        } catch {
            throw RelayClientError.logReadFailed
        }
        return contents
    }

    public static func clearLogFile() {
        guard let url = PackageLogger.logFileURL else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            PackageLogger.log(from: String(describing: self.self), level: .info, message: "Failed to clear log file. Likely no log file exists.")
        }
        
    }

    
    // MARK: Private functions
    private func buildHostUrl(serverUrl: String, pathnamePrefix: String?) throws -> String {
        if serverUrl.isEmpty {
            let errorMessage = "Server Url is required"
            logger.error("\(errorMessage)")
            throw RelayClientError.invalidServerURL
        }
        // The host is keyed on the origin plus the mount path, so a server URL given with a
        // path of its own ("https://relay.example.com/") must key the same host the request
        // path does, which takes only the scheme, host and port.
        guard let url = URL(string: serverUrl), let host = url.host else {
            throw RelayClientError.invalidServerURL
        }
        var components = URLComponents()
        components.scheme = url.scheme
        components.host = host
        components.port = url.port
        guard let origin = components.string else {
            throw RelayClientError.invalidServerURL
        }
        return origin + RelayPathPrefix.normalized(pathnamePrefix)
    }
    
    private func retrieveHost(origRequest: URLRequest, pathnamePrefix: String?) async throws -> Host? {
        guard let relayUrl = origRequest.url else {
            let errorMessage = "Unable to create URL from relayPath"
            logger.error("\(errorMessage)")
            throw RelayClientError.invalidRequestURL
        }

        var components = URLComponents()
        components.scheme = relayUrl.scheme
        components.host = relayUrl.host
        components.port = relayUrl.port

        guard let hostStr = components.string else {
            let errorMessage = "Unable to create String from URL components"
            logger.error("\(errorMessage)")
            throw RelayClientError.invalidURLComponents
        }
        
        let updatedHostStr = hostStr + RelayPathPrefix.normalized(pathnamePrefix)
        return try await instantiateHost(hostStr: updatedHostStr)
    }
    
    private func instantiateHost(hostStr: String) async throws -> Host {
        let hostSettings = await settingsStore.settings(for: hostStr)
        let callerConfigured = await settingsStore.isConfiguredByCaller(for: hostStr)
        return try await hostRegistry.resolveHost(for: hostStr) {
            try await Host(hostUrl: hostStr,
                           relay: self,
                           httpClient: self.httpClient,
                           settings: hostSettings,
                           settingsAreCallerConfigured: callerConfigured)
        }
    }

    private func recreateHost(hostStr: String) async throws -> Host {
        let hostSettings = await settingsStore.settings(for: hostStr)
        let callerConfigured = await settingsStore.isConfiguredByCaller(for: hostStr)
        let host = try await Host(hostUrl: hostStr,
                                  relay: self,
                                  httpClient: self.httpClient,
                                  settings: hostSettings,
                                  settingsAreCallerConfigured: callerConfigured)
        await hostRegistry.replaceHost(for: hostStr, host: host)
        return host
    }
    
    private func validateHostSettings(_ settings: RelayHostSettings) throws -> RelayHostSettings {
        guard settings.minPairs > 0 else {
            let errorMessage = "minPairs must be greater than 0"
            logger.error("\(errorMessage)")
            throw errorMessage.relayError
        }
        guard settings.basePairs >= settings.minPairs else {
            let errorMessage = "basePairs must be greater than or equal to minPairs"
            logger.error("\(errorMessage)")
            throw errorMessage.relayError
        }
        guard settings.maxPairs >= settings.basePairs else {
            let errorMessage = "maxPairs must be greater than or equal to basePairs"
            logger.error("\(errorMessage)")
            throw errorMessage.relayError
        }
        guard settings.acquisitionWaitTime >= 0 else {
            let errorMessage = "acquisitionWaitTime must be greater than or equal to 0"
            logger.error("\(errorMessage)")
            throw errorMessage.relayError
        }
        guard (60...600).contains(settings.keepAliveInterval) else {
            let errorMessage = "keepAliveInterval must be between 60 and 600 seconds"
            logger.error("\(errorMessage)")
            throw errorMessage.relayError
        }

        return RelayHostSettings(minPairs: settings.minPairs,
                                 basePairs: settings.basePairs,
                                 maxPairs: settings.maxPairs,
                                 keepAliveInterval: settings.keepAliveInterval,
                                 acquisitionWaitTime: settings.acquisitionWaitTime)
    }

    func runWithOptionalTimeout<T>(_ timeout: TimeInterval?,
                                   operation: @escaping @Sendable () async throws -> T) async throws -> T {
        guard let timeout else {
            return try await operation()
        }

        guard timeout > 0 else {
            throw RelayClientError.invalidConfiguration("timeout must be greater than 0; got \(timeout)")
        }

        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }

            group.addTask {
                let nanoseconds = UInt64(timeout * 1_000_000_000)
                try await Task.sleep(nanoseconds: nanoseconds)
                throw RelayClientError.operationTimedOut(timeout)
            }

            defer { group.cancelAll() }

            guard let firstResult = try await group.next() else {
                throw RelayClientError.networkFailure
            }
            return firstResult
        }
    }
    
    /// A non-positive timeout is a mistake in the call, not a timeout that happened.
    private func validateTimeout(_ timeout: TimeInterval?) throws {
        if let timeout, timeout <= 0 {
            throw RelayClientError.invalidConfiguration("timeout must be greater than 0; got \(timeout)")
        }
    }
}




