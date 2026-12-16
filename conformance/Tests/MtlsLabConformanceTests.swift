import os
import XCTest
import Relay

/// Client certificate data path rows against the shared lab (work item 17367): A1, A3, R4, R4c,
/// R5 and R6. They need the keychain a signed host app has, so they live here, not in RelayTests.
///
/// Skipped unless `MTE_MTLS_LAB` names the lab folder (`.reports/tls-native-lab`, the one holding
/// `tls/`); set it in the scheme's Test action. Bring the lab up on the Mac per its README fix 5
/// (with fix 1 for R5), and add `127.0.0.1 relay.mte.test` to `/etc/hosts`. For R4 and R6 start
/// the lab's driver first:
///
///     xcrun simctl spawn booted log stream --level info \
///       --predicate 'eventMessage CONTAINS "MTLS_LAB_STEP"' | bash rows.sh
final class MtlsLabConformanceTests: XCTestCase {

    private static let password = "mte-lab"
    private static let siteA = "https://localhost:8443"
    private static let markers = Logger(subsystem: "com.eclypses.relay.conformance", category: "MtlsLab")

    private var tls: URL!

    override func setUpWithError() throws {
        guard let lab = ProcessInfo.processInfo.environment["MTE_MTLS_LAB"], !lab.isEmpty else {
            throw XCTSkip("MTE_MTLS_LAB is not set; the lab rows run on a Mac with the lab up")
        }
        tls = URL(fileURLWithPath: lab).appendingPathComponent("tls")
    }

    // MARK: Helpers

    private func identity(_ name: String) throws -> RelayClientIdentity {
        let data = try Data(contentsOf: tls.appendingPathComponent("\(name)-3des.p12"))
        return try RelayClientIdentity.pkcs12(data, password: Self.password)
    }

    private func certificateDER(_ name: String) throws -> Data {
        let pem = try String(contentsOf: tls.appendingPathComponent("\(name).crt"), encoding: .utf8)
        let base64 = pem.components(separatedBy: "\n").filter { !$0.hasPrefix("-----") }.joined()
        return try XCTUnwrap(Data(base64Encoded: base64))
    }

    private func makeRelay(_ identity: RelayClientIdentity?, keepAlive: TimeInterval? = nil) async throws -> Relay {
        let der = try Data(contentsOf: tls.appendingPathComponent("ca.der"))
        let ca = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        let relay = try await Relay(httpClient: URLSessionRelayHTTPClient(
            tls: RelayTLSOptions(clientIdentity: identity, trustedCertificates: [ca])))
        if let keepAlive {
            try await relay.adjustRelaySettings(serverUrl: Self.siteA,
                                                settings: RelayHostSettings(keepAliveInterval: keepAlive))
        }
        return relay
    }

    private func get(_ relay: Relay, _ path: String) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await relay.dataTask(with: URLRequest(url: URL(string: Self.siteA + path)!))
        return (data, try XCTUnwrap(response as? HTTPURLResponse))
    }

    private func echoedHeaders(_ response: HTTPURLResponse) throws -> [String: String] {
        let raw = try XCTUnwrap(response.value(forHTTPHeaderField: "X-Echo-Headers"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: String])
    }

    private func step(_ name: String) {
        Self.markers.info("MTLS_LAB_STEP \(name, privacy: .public)")
        print("MTLS_LAB_STEP \(name)")
    }

    private func reason(_ error: Error) -> String? {
        guard case .clientCertificateRefused(let reason, _)? = error as? RelayClientError else { return nil }
        return reason
    }

    /// A 1 MiB multipart upload to testorigin and its download, both through the relay.
    private func uploadAndDownload(_ relay: Relay) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("mtls-\(UUID().uuidString).bin")
        let payload = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0) })
        try payload.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let body = UploadBody(writer: try RelayMultipartWriter(fileURL: file))
        relay.relayStreamDelegate = body
        var request = URLRequest(url: URL(string: Self.siteA + "/api/files/upload")!)
        request.httpMethod = "POST"
        request.setValue(body.writer.contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(String(body.writer.contentLength), forHTTPHeaderField: "Content-Length")
        let (data, _) = try await relay.uploadFileStream(request: request)
        let receipt = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let saved = try XCTUnwrap((receipt["file"] as? [String: Any])?["savedFilename"] as? String)

        let target = FileManager.default.temporaryDirectory.appendingPathComponent("mtls-down-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: target) }
        _ = try await relay.downloadFile(with: URLRequest(url: URL(string: Self.siteA + "/api/files/download/stream/\(saved)")!),
                                         to: target)
        XCTAssertEqual(try Data(contentsOf: target), payload)
    }

    // MARK: Rows

    /// A1: discovery, pair, GET, POST, an event stream, an upload and a download with an identity.
    func testA1EveryEntryPointWorksWithAnIdentity() async throws {
        let relay = try await makeRelay(try identity("client"))
        let (_, got) = try await get(relay, "/echo")
        XCTAssertEqual(got.statusCode, 200)

        var post = URLRequest(url: URL(string: Self.siteA + "/echo")!)
        post.httpMethod = "POST"
        post.httpBody = Data("mtls".utf8)
        let (echoed, _) = try await relay.dataTask(with: post)
        XCTAssertEqual(String(decoding: echoed, as: UTF8.self), "mtls")

        var events = 0
        let stream = URLRequest(url: URL(string: Self.siteA + "/sse/counter?events=3&intervalMs=100")!)
        for try await event in relay.request(with: stream) {
            if case .chunk(let data) = event {
                events += String(decoding: data, as: UTF8.self).components(separatedBy: "data:").count - 1
            }
        }
        XCTAssertEqual(events, 3)

        try await uploadAndDownload(relay)
    }

    /// A3: an identity stored with `SecItemAdd` and referenced by label.
    func testA3AKeychainIdentityWorks() async throws {
        let label = "mtls-lab-\(UUID().uuidString)"
        let p12 = try Data(contentsOf: tls.appendingPathComponent("client-3des.p12"))
        var items: CFArray?
        XCTAssertEqual(SecPKCS12Import(p12 as CFData, [kSecImportExportPassphrase as String: Self.password] as CFDictionary, &items),
                       errSecSuccess)
        let first = try XCTUnwrap((items as? [[String: Any]])?.first)
        let secIdentity = first[kSecImportItemIdentity as String] as! SecIdentity
        let attributes: [String: Any] = [kSecValueRef as String: secIdentity, kSecAttrLabel as String: label]
        XCTAssertEqual(SecItemAdd(attributes as CFDictionary, nil), errSecSuccess)
        defer {
            let query: [String: Any] = [kSecClass as String: kSecClassIdentity, kSecAttrLabel as String: label]
            SecItemDelete(query as CFDictionary)
        }
        let relay = try await makeRelay(.keychain(label: label))
        let (_, response) = try await get(relay, "/echo")
        XCTAssertEqual(response.statusCode, 200)
    }

    /// R5: after `setClientIdentity(second)` the next GET succeeds with no error and the origin sees
    /// `second` in `Client-Cert` (lab fix 1); an upload works too. `client` there means iOS resumed
    /// a TLS session across URLSessions (Decision 9); record it.
    func testR5RotationRepairsBeforeTheNextCall() async throws {
        let relay = try await makeRelay(try identity("client"))
        _ = try await get(relay, "/echo")
        try await relay.setClientIdentity(try identity("second"))

        let (_, response) = try await get(relay, "/echo")
        let clientCert = try XCTUnwrap(try echoedHeaders(response).first { $0.key.lowercased() == "client-cert" }?.value,
                                       "no Client-Cert; apply lab fix 1 (forward_client_cert)")
        let presented = Data(base64Encoded: clientCert.trimmingCharacters(in: CharacterSet(charactersIn: ":")))
        if presented == (try certificateDER("client")) {
            print("MTLS_LAB_RESULT R5: Client-Cert is client.crt, so iOS resumed across URLSessions (Decision 9)")
        }
        XCTAssertEqual(presented, try certificateDER("second"))
        try await uploadAndDownload(relay)
    }

    /// R4, R6 and R4c: `revocable` is revoked under an open event stream; the next call is
    /// `handshake_refused`; then 70 s idle with no keep-alive, one refused call, and a rotation
    /// to `client` that works within two calls. The driver counts the server log.
    func testR4ThenR6ThenR4cAgainstARevokedIdentity() async throws {
        let relay = try await makeRelay(try identity("revocable"), keepAlive: 60)
        _ = try await get(relay, "/echo")
        defer {
            step("RESET")
            step("END")
        }

        let counter = Task { () -> Error? in
            do {
                let request = URLRequest(url: URL(string: Self.siteA + "/sse/counter?events=1000&intervalMs=1000")!)
                for try await _ in relay.request(with: request) {}
                return nil
            } catch {
                return error
            }
        }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        step("REVOKE")
        let streamEnd = await withTaskGroup(of: Error??.self) { group -> Error?? in
            group.addTask { await counter.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                return .some(nil)
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        counter.cancel()
        XCTAssertNotNil(streamEnd ?? nil, "R4: the open stream ended when the relay applied the revocation")

        do {
            _ = try await get(relay, "/echo")
            return XCTFail("R4: the call after the revocation succeeded")
        } catch {
            print("MTLS_LAB_RESULT R4: \(error)")
            guard reason(error) == "handshake_refused" else {
                return XCTFail("R4: expected handshake_refused, got \(error); R6 runs only after it")
            }
        }

        step("R6_IDLE_BEGIN")
        try await Task.sleep(nanoseconds: 70_000_000_000)
        step("R6_IDLE_END")
        step("R6_CALL_BEGIN")
        do {
            _ = try await get(relay, "/echo")
            XCTFail("R6: the call succeeded")
        } catch {
            XCTAssertNotNil(reason(error), "R6: expected clientCertificateRefused, got \(error)")
        }
        try await Task.sleep(nanoseconds: 10_000_000_000)
        step("R6_CALL_END")

        try await relay.setClientIdentity(try identity("client"))
        var rotated = false
        for attempt in 1...2 where !rotated {
            do {
                _ = try await get(relay, "/echo")
                rotated = true
            } catch {
                print("MTLS_LAB_RESULT R4c attempt \(attempt): \(error)")
            }
        }
        XCTAssertTrue(rotated, "R4c: the rotated identity was not presented within two calls")
    }
}

/// Writes a multipart body into the stream `uploadFileStream` hands the delegate.
private final class UploadBody: RelayStreamDelegate {
    let writer: RelayMultipartWriter

    init(writer: RelayMultipartWriter) {
        self.writer = writer
    }

    func getRequestBodyStream(outputStream: OutputStream) {
        try? writer.write(to: outputStream)
        outputStream.close()
    }
}
