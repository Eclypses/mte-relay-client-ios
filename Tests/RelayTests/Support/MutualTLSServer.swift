import Foundation
import Network
import Security

/// An HTTPS server inside the test process that requires a client certificate.
///
/// Built on `NWListener` with tickets and resumption on. The verify block records every full
/// handshake: the client's leaf and whether it was accepted. A leaf in `refuse` is refused, as a
/// revoked or disallowed certificate would be. Each connection answers one request and closes.
final class MutualTLSServer: @unchecked Sendable {

    /// One verify block call, which only a full handshake makes.
    struct Handshake {
        let leaf: Data?
        let accepted: Bool
    }

    enum Behavior {
        /// Reads one HTTP/1.1 request with a `Content-Length` body and answers from the closure.
        case http((_ method: String, _ path: String) -> (Int, [String: String], Data))
        /// Reads raw bytes without parsing for `seconds` after the handshake, then closes.
        case drain(seconds: Double)
    }

    private let identity: SecIdentity
    private let clientCA: SecCertificate
    private let refuse: Set<Data>
    private let maxVersion: tls_protocol_version_t?
    private let behavior: Behavior
    private let queue = DispatchQueue(label: "MutualTLSServer")
    private let lock = NSLock()
    private var recordedHandshakes: [Handshake] = []
    private var recordedRequestLines: [String] = []
    private var accepted = 0
    private var drained = 0
    private var listener: NWListener?
    private var connections: [NWConnection] = []

    init(identity: SecIdentity,
         clientCA: SecCertificate,
         refuse: Set<Data> = [],
         maxVersion: tls_protocol_version_t? = nil,
         behavior: Behavior) {
        self.identity = identity
        self.clientCA = clientCA
        self.refuse = refuse
        self.maxVersion = maxVersion
        self.behavior = behavior
    }

    var handshakes: [Handshake] { locked { recordedHandshakes } }
    var requestLines: [String] { locked { recordedRequestLines } }
    /// TCP connections accepted, refused handshakes included.
    var connectionCount: Int { locked { accepted } }
    var bytesDrained: Int { locked { drained } }

    /// Starts listening on a free port and returns `https://localhost:<port>`.
    func start() async throws -> URL {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        guard let local = sec_identity_create(identity) else {
            throw MutualTLSServerError("sec_identity_create returned nil")
        }
        sec_protocol_options_set_local_identity(options, local)
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
        sec_protocol_options_set_tls_tickets_enabled(options, true)
        sec_protocol_options_set_tls_resumption_enabled(options, true)
        if let maxVersion {
            sec_protocol_options_set_max_tls_protocol_version(options, maxVersion)
        }
        let anchor = clientCA
        let refused = refuse
        sec_protocol_options_set_verify_block(options, { [weak self] _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            SecTrustSetPolicies(secTrust, SecPolicyCreateSSL(false, nil))
            SecTrustSetAnchorCertificates(secTrust, [anchor] as CFArray)
            SecTrustSetAnchorCertificatesOnly(secTrust, true)
            let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate]
            let leaf = chain?.first.map { SecCertificateCopyData($0) as Data }
            var ok = SecTrustEvaluateWithError(secTrust, nil)
            if let leaf, refused.contains(leaf) { ok = false }
            self?.record(Handshake(leaf: leaf, accepted: ok))
            complete(ok)
        }, queue)

        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        let once = Once()
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard let port = listener.port?.rawValue, once.claim() else { return }
                    continuation.resume(returning: URL(string: "https://localhost:\(port)")!)
                case .failed(let error):
                    if once.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        let open = locked { () -> [NWConnection] in
            let all = connections
            connections.removeAll()
            return all
        }
        open.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        locked {
            accepted += 1
            connections.append(connection)
        }
        let behavior = self.behavior
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, case .ready = state else { return }
            switch behavior {
            case .http(let respond):
                self.readRequest(connection, buffer: Data(), respond: respond)
            case .drain(let seconds):
                self.drain(connection, seconds: seconds)
            }
        }
        connection.start(queue: queue)
    }

    private func readRequest(_ connection: NWConnection,
                             buffer: Data,
                             respond: @escaping (String, String) -> (Int, [String: String], Data)) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
                let lines = head.components(separatedBy: "\r\n")
                let length = lines.dropFirst().compactMap { line -> Int? in
                    let parts = line.split(separator: ":", maxSplits: 1)
                    guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
                    return Int(parts[1].trimmingCharacters(in: .whitespaces))
                }.first ?? 0
                if buffer.distance(from: end.upperBound, to: buffer.endIndex) >= length {
                    self.answer(connection, requestLine: lines.first ?? "", respond: respond)
                    return
                }
            }
            if error != nil || isComplete {
                connection.cancel()
                return
            }
            self.readRequest(connection, buffer: buffer, respond: respond)
        }
    }

    private func answer(_ connection: NWConnection,
                        requestLine: String,
                        respond: (String, String) -> (Int, [String: String], Data)) {
        locked { recordedRequestLines.append(requestLine) }
        let parts = requestLine.split(separator: " ")
        let method = parts.first.map(String.init) ?? ""
        let path = parts.count > 1 ? String(parts[1]) : ""
        let (status, headers, body) = respond(method, path)
        var head = "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))\r\n"
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n"
        for (name, value) in headers {
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }

    private func drain(_ connection: NWConnection, seconds: Double) {
        queue.asyncAfter(deadline: .now() + seconds) {
            connection.cancel()
        }
        receiveRaw(connection)
    }

    private func receiveRaw(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data {
                self.locked { self.drained += data.count }
            }
            if error == nil && !isComplete {
                self.receiveRaw(connection)
            }
        }
    }

    private func record(_ handshake: Handshake) {
        locked { recordedHandshakes.append(handshake) }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Resumes a continuation once from a handler that may fire more than once.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }
}

struct MutualTLSServerError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
