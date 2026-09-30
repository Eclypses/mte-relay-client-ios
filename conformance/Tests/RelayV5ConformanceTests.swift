import XCTest
import Relay

/// The v5 client guide's acceptance run, against a real relay, on a simulator with real MTE.
///
/// Two vantage points are needed, because the point of the header work is that a name travels
/// on exactly one of two channels and neither is visible from the other:
///
///  - **The hop.** A `URLProtocol` registered on the relay's own session configuration records
///    what actually goes out, which is the only way to see what is in the clear between the
///    app and the relay.
///  - **The origin.** The echo service reflects the request it received in `X-Echo-Headers`,
///    the source of truth for what came out the other side.
///
/// Steps needing domain configuration the relay does not have skip themselves with the reason
/// rather than passing quietly, and read the configuration rather than naming routes or
/// headers, so a config change is picked up instead of breaking a run.
///
/// Run with:
///   cd conformance && xcodegen generate
///   xcodebuild test -project RelayConformance.xcodeproj -scheme RelayConformance \
///     -destination "id=<simulator udid>"
final class RelayV5ConformanceTests: XCTestCase {

    private static let defaultRelay = "https://dev-mrs-v5-jsonplaceholder.eclypses.com"
    private static let routeHeader = "X-MTE-Relay-Route"

    private var relayURL: String {
        ProcessInfo.processInfo.environment["MTE_V5_RELAY_URL"].flatMap { $0.isEmpty ? nil : $0 }
            ?? Self.defaultRelay
    }

    // MARK: hop recording

    /// Records every request that leaves on the relay's session, then lets it proceed.
    ///
    /// A `URLProtocol` rather than a wrapper around `RelayHTTPClient`: the streaming paths get
    /// a real `URLSession` from the transport and drive it themselves, so intercepting at the
    /// protocol layer is the only place that sees all of them. It records and declines to
    /// handle, so the request is served normally.
    final class HopRecorder: URLProtocol {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var _hops: [(url: URL, headers: [String: String])] = []

        static var hops: [(url: URL, headers: [String: String])] {
            lock.lock(); defer { lock.unlock() }
            return _hops
        }

        static func reset() {
            lock.lock(); _hops.removeAll(); lock.unlock()
        }

        override class func canInit(with request: URLRequest) -> Bool {
            if let url = request.url {
                lock.lock()
                _hops.append((url, request.allHTTPHeaderFields ?? [:]))
                lock.unlock()
            }
            return false  // record only; let the normal loader serve it
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    }

    private func makeRelay() async throws -> Relay {
        let configuration = URLSessionRelayHTTPClient.relayDefault()
        configuration.protocolClasses = [HopRecorder.self] + (configuration.protocolClasses ?? [])
        return try await Relay(httpClient: URLSessionRelayHTTPClient(configuration: configuration))
    }

    /// Frame POSTs: everything that is not an auth, pair or keepalive call.
    private func frameHops() -> [(url: URL, headers: [String: String])] {
        HopRecorder.hops.filter { !$0.url.path.hasPrefix("/api/mte-") }
    }

    private func hopHeader(_ hop: (url: URL, headers: [String: String]), _ name: String) -> String? {
        hop.headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    override func setUp() {
        super.setUp()
        HopRecorder.reset()
    }

    // MARK: helpers

    private func send(_ path: String,
                      unencryptedHeaders: [String]? = nil,
                      headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: URL(string: relayURL + path)!)
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        let relay = try await makeRelay()
        let (data, response) = try await relay.dataTask(with: request,
                                                        unencryptedHeaders: unencryptedHeaders)
        return (data, try XCTUnwrap(response as? HTTPURLResponse))
    }

    /// The headers the origin actually saw.
    private func originHeaders(_ response: HTTPURLResponse) throws -> [String: String] {
        let raw = try XCTUnwrap(response.value(forHTTPHeaderField: "X-Echo-Headers"),
                                "no X-Echo-Headers; is this route the echo service?")
        let object = try JSONSerialization.jsonObject(with: Data(raw.utf8))
        return try XCTUnwrap(object as? [String: String])
    }

    private func originHeader(_ response: HTTPURLResponse, _ name: String) throws -> String? {
        try originHeaders(response).first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// The relay's discovery object, fetched with a plain request so no relay code is involved.
    ///
    /// `frameVersions` is mandatory: without it the relay takes this for a pre version 2 SDK
    /// and answers 478 with an ERROR frame, which is not JSON.
    private func discovery() async throws -> [String: Any] {
        let url = URL(string: relayURL + "/api/mte-relay?frameVersions=2")!
        let (data, _) = try await URLSession(configuration: .ephemeral).data(from: url)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (object?["relay"] as? [String: Any]) ?? [:]
    }

    // MARK: the run

    func testASessionStartsAndAnEncryptedRequestReachesTheOrigin() async throws {
        let (_, response) = try await send("/echo")

        XCTAssertEqual(response.statusCode, 200)
        // A decrypted echo is itself proof that auth and Kyber pairing succeeded. An
        // incompatible protocol, encode type or Kyber strength would have failed session start.
        XCTAssertNotNil(response.value(forHTTPHeaderField: "X-Echo-Headers"))
    }

    func testHeadersAreEncryptedByDefaultAndStillReachTheOrigin() async throws {
        let (_, response) = try await send("/echo", headers: ["X-Tenant-Id": "acme"])

        XCTAssertEqual(try originHeader(response, "X-Tenant-Id"), "acme")
        for hop in frameHops() {
            XCTAssertNil(hopHeader(hop, "X-Tenant-Id"),
                         "X-Tenant-Id must not be readable on the hop by default")
        }
    }

    func testANamedHeaderTravelsInTheClearAndReachesTheOrigin() async throws {
        let allowed = (try await discovery()["forwardPlainHeaders"] as? [String])?
            .first { $0 != "*" }
        try XCTSkipIf(allowed == nil, "domain forwards no plain headers")
        let name = try XCTUnwrap(allowed)

        let (_, response) = try await send("/echo",
                                           unencryptedHeaders: [name],
                                           headers: [name: "123", "X-Tenant-Id": "acme"])

        let framePost = try XCTUnwrap(frameHops().first, "no frame POST recorded")
        // The named one is on the hop, where a gateway can read it...
        XCTAssertEqual(hopHeader(framePost, name), "123")
        // ...the unnamed one is not, and the frame still declares itself binary.
        XCTAssertNil(hopHeader(framePost, "X-Tenant-Id"))
        XCTAssertEqual(hopHeader(framePost, "Content-Type"), "application/octet-stream")

        // Both arrive at the origin, by different routes: one forwarded from the hop because
        // the operator allowed that name, the other carried inside the encrypted frame.
        XCTAssertEqual(try originHeader(response, name), "123")
        XCTAssertEqual(try originHeader(response, "X-Tenant-Id"), "acme")
    }

    func testAHeaderTheDomainDoesNotAllowIsExposedButNeverArrives() async throws {
        let allowed = (try await discovery()["forwardPlainHeaders"] as? [String]) ?? []
        let notAllowed = "x-tenant-id"
        try XCTSkipIf(allowed.contains(notAllowed) || allowed.contains("*"),
                      "this name is allowed on the domain")

        let (_, response) = try await send("/echo",
                                           unencryptedHeaders: [notAllowed],
                                           headers: ["X-Tenant-Id": "dropped"])

        let framePost = try XCTUnwrap(frameHops().first)
        XCTAssertEqual(hopHeader(framePost, "X-Tenant-Id"), "dropped", "it was exposed on the hop")
        XCTAssertNil(try originHeader(response, "X-Tenant-Id"),
                     "and the relay did not forward it, which is what the warning is about")
    }

    func testEveryRelayCallCarriesTheRoutingToken() async throws {
        _ = try await send("/echo")

        let pairCalls = HopRecorder.hops.filter { $0.url.path.hasSuffix("/api/mte-pair") }
        XCTAssertFalse(pairCalls.isEmpty, "expected a pair call")
        for call in pairCalls {
            XCTAssertNotNil(hopHeader(call, Self.routeHeader),
                            "pair must echo the routing token")
        }
        for frame in frameHops() {
            XCTAssertNotNil(hopHeader(frame, Self.routeHeader),
                            "every frame POST must carry a routing token")
        }
    }

    func testTheRelaysOwnHeadersDoNotReachTheCallerButTheOriginsDo() async throws {
        let (_, response) = try await send("/echo?setCookie_session=abc")

        // x-mte-plain-forwarded is the relay reporting what it merged from the hop. It travels
        // inside the encrypted frame and is the relay describing itself, so it is stripped.
        XCTAssertNil(response.value(forHTTPHeaderField: "x-mte-plain-forwarded"),
                     "the relay's own forwarding report must not reach the caller")

        // Set-Cookie is different, and deliberately so. The origin set it; a v5 relay with the
        // cookie feature moves it out of the frame onto the real HTTP response, where this
        // client's cookie store takes it. Surfacing it is what the caller would have seen
        // without MTE in the path, so hiding it would be the library removing something that
        // is not its to remove. The defensive strip covers only a Set-Cookie arriving inside
        // the frame, which a v5 relay does not send and which unit tests cover.
        XCTAssertEqual(response.value(forHTTPHeaderField: "Set-Cookie"), "session=abc",
                       "the origin's cookie should reach the caller as it would unrelayed")

        // Nothing the relay addressed to this client. X-MTE-Relay-Route is echoed on every
        // response, so merging the hop's headers without excluding it would hand callers the
        // routing token.
        for (name, _) in response.allHeaderFields {
            let header = (name as? String)?.lowercased() ?? ""
            XCTAssertFalse(header.hasPrefix("x-mte-relay-"),
                           "the relay's own header reached the caller: \(header)")
        }

        // The hop's Content-Type describes the frame, not this body.
        XCTAssertNotEqual(response.value(forHTTPHeaderField: "Content-Type"),
                          "application/octet-stream",
                          "octet-stream is the frame's type, not the origin's")
    }

    func testAPassThroughRouteIsSentUnframed() async throws {
        let routes = try await discovery()["passThroughRoutes"] as? [String] ?? []
        try XCTSkipIf(routes.isEmpty, "domain configures no pass_through_routes")

        // Whatever the domain lists, not a name guessed here.
        let entry = routes[0]
        let route = entry.hasSuffix("*") ? String(entry.dropLast()) + "probe" : entry

        let (_, response) = try await send(route)

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertTrue(HopRecorder.hops.contains { $0.url.path == route },
                      "a pass-through route must be requested at its own path")
        XCTAssertFalse(HopRecorder.hops.contains { $0.url.path == "/" },
                       "it must not be sent as a frame to POST /")
    }

    func testAnOversizedRequestIsRejectedBeforeUpload() async throws {
        let limit = try await discovery()["maxRequestBodyBytes"] as? Int ?? 0
        try XCTSkipIf(limit <= 0, "domain sets no maxRequestBodyBytes")

        // A body comfortably under the limit round-trips. "Comfortably" is 1%: frame v2
        // splits a body into maxFrameBytes frames and each carries its own envelope and MKE
        // overhead (~277 bytes per 64 KiB), so a 40 MiB body grows by ~177 KB. The 4096 this
        // used to leave was refused, correctly, as requestTooLarge measuring the frame.
        var under = URLRequest(url: URL(string: relayURL + "/echo")!)
        under.httpMethod = "POST"
        under.httpBody = Data(count: limit - limit / 100)
        let relay = try await makeRelay()
        let (_, okResponse) = try await relay.dataTask(with: under)
        XCTAssertEqual((okResponse as? HTTPURLResponse)?.statusCode, 200)

        // A body at the limit does not: the frame around it is larger, so the client stops it
        // rather than spending the upload to be told 413.
        HopRecorder.reset()
        var atLimit = URLRequest(url: URL(string: relayURL + "/echo")!)
        atLimit.httpMethod = "POST"
        atLimit.httpBody = Data(count: limit)
        do {
            _ = try await relay.dataTask(with: atLimit)
            XCTFail("a body at the limit must be rejected client-side, not 413'd")
        } catch let error as RelayClientError {
            guard case .requestTooLarge(let size, let reported, let measuring) = error else {
                return XCTFail("expected requestTooLarge, got \(error)")
            }
            XCTAssertEqual(reported, limit)
            XCTAssertGreaterThan(size, limit, "the frame is larger than the body it carries")
            XCTAssertEqual(measuring, RelayClientError.measuringFrame)
        }
        XCTAssertTrue(frameHops().isEmpty, "nothing should have been sent")
    }

    func testTheClientsViewOfTheDomainMatchesWhatTheServerStates() async throws {
        // Proves any skip above is the domain's configuration and not this client failing to
        // read it. Fetched with a plain request, so no relay code is involved.
        let relayObject = try await discovery()
        XCTAssertFalse(relayObject.isEmpty, "this server returned no discovery object at all")

        // Members this client reads, all present in frame v2 discovery. protocolVersion and
        // streaming were the pre version 2 names; frameVersions and features replaced them.
        for key in ["frameVersions", "features", "maxFrameBytes", "sequenceWindow",
                    "maxRequestBodyBytes", "forwardBrowserCookies"] {
            XCTAssertNotNil(relayObject[key], "\(key) should always be present")
        }
        XCTAssertEqual(relayObject["kyberStrength"] as? Int, 1024,
                       "a mismatch here would fail session start, so the run would not get here")
    }
}
