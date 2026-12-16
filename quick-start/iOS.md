---
title: MTE Relay Client for iOS using Swift
sidebar_label: iOS
description: An MTE Relay client for iOS applications.
sidebar_custom_props:
  icon: ios
---

<!-- site-only
**Current SDK release: `%%V5_SWIFT_CLIENT%%`.**

:::tip[Upgrading from v4?]
See [Migrating from v4](./migrating-from-v4/iOS.md) for what changed and how to update your code.
:::
-->

## Introduction

This Swift Package provides the Eclypses MTE Relay Client for iOS. It enables secure, encrypted HTTP(S) communication between your iOS app and your backend via an MTE Relay server. Requests you already build with `URLRequest` are transparently encrypted with MTE (including Kyber-1024 post-quantum key exchange) and relayed to the server, which decrypts them and forwards them to your real backend.

**Purpose of the Relay Client:**

- Securely relay ordinary HTTP requests to your backend
- Protect sensitive headers and bodies with MTE encryption
- Stream large files efficiently without loading them into memory
- Drop-in shaped: build the `URLRequest` you already build, receive `(Data, URLResponse)` as you already do

:::tip Comprehensive Documentation
This guide provides a quick-start for experienced developers. For detailed examples, streaming/upload APIs, troubleshooting, and in-depth explanations, see the **[complete documentation on GitHub](https://github.com/Eclypses/mte-relay-client-ios)**.
:::

<!-- not-in-skill -->
### With an AI coding assistant

The MTE Relay integration skill teaches an AI coding assistant to add this library to an existing app: it finds where the app sends its requests, points them at your relay, and leaves the rest of your code alone. Download [integrate-mte-relay-mobile.zip](https://relay.eclypses.com/skills/integrate-mte-relay-mobile.zip) and unzip it into your assistant's skills folder. For Claude Code that is `~/.claude/skills/` for every project, or `.claude/skills/` inside one project. Then ask the assistant to send the app's API requests through your MTE Relay server.
<!-- /not-in-skill -->

## Prerequisites

- iOS 16.0 or later
- Swift 5.7 or later
- Xcode 14.0 or later
- **MTE core 4.2.1** (via `mte-client-ios`) — resolved automatically as a Swift Package dependency; no separate download required
- Access to an MTE Relay server instance. Point requests at the relay server URL, not your backend URL
- A code-signed app — Relay keeps a small host record in the keychain. Ad-hoc signing is enough and no entitlements file is needed. A generated or CI project that disables signing builds fine and then fails on the first request; set `CODE_SIGNING_ALLOWED: YES` and `CODE_SIGN_IDENTITY: "-"`

## Installation

### Swift Package Manager (Recommended)

1. In Xcode, go to **File > Add Package Dependencies...**
2. Enter the package URL: `https://github.com/Eclypses/mte-relay-client-ios.git`
3. Choose the **Up to Next Major Version** rule starting from `5.4.1` and add the **Relay** product to your target.

> If you received the package as a local drop rather than from GitHub, declare it by
> path instead — both halves are required:
>
> ```yaml
> # XcodeGen project.yml. Paths are relative to this file.
> packages:
>   Relay:                                # your key, anything you like
>     path: ../mte-relay-client-ios
> targets:
>   YourApp:
>     dependencies:
>       - package: Relay                  # the key above, not the package identity
>         product: Relay
> ```
>
> ```swift
> // Package.swift
> dependencies: [ .package(path: "../mte-relay-client-ios") ]
> ```

The `Mte` dependency (from `mte-client-ios`) is resolved transitively — no extra setup.

## Setup

1. Import the module:

```swift
import Relay
```

2. Create a `Relay` instance. `init()` is `async throws`. Pairing with the server happens automatically on the first request.

```swift
import Foundation
import Relay

final class YourNetworkManager {
    // Not passed to Relay() — Relay derives the host it pairs with from each
    // URLRequest, so the relay server URL belongs in the requests you build.
    private let relayServerUrl = URL(string: "https://your-relay-server.com")!

    private var relay: Relay?

    // Relay() is async throws, so create it on first use. The async is absorbed
    // by a function that was already async, leaving your views unchanged.
    private func relayInstance() async throws -> Relay {
        if let relay { return relay }
        let relay = try await Relay()
        self.relay = relay
        return relay
    }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await relayInstance().dataTask(with: request)
    }
}
```

Caching it like this needs a **reference type** — a `struct` cannot mutate stored
state from a non-`mutating` async method. If your network layer is a struct today,
make it a `final class`.

Reuse one `Relay`; it holds the pairs established with each host. Creating it in
an initializer instead makes that initializer `async throws` and pushes the same
requirement onto everything that constructs it — usually an optional `@State`
plus `.task` in SwiftUI. Creating it on first use avoids that entirely.


## Usage

The request methods are asynchronous and throw — use `try await` and a `do/catch` (`for try await` over `request(with:)`'s stream). The examples call `relayInstance()`, the accessor from Setup, because the stored `relay` is optional until first use.

> **Important:** point your `URLRequest` at your **MTE Relay server URL**, not your backend API URL. The relay server decrypts the request and forwards it to your actual backend.

### GET Request

```swift
var request = URLRequest(url: URL(string: "https://your-relay-server.com/api/users/123")!)
request.httpMethod = "GET"
request.addValue("application/json", forHTTPHeaderField: "Accept")
request.addValue("Bearer abc123", forHTTPHeaderField: "Authorization")

// Every header on the request is encrypted by default — there is nothing to pass here.
// `unencryptedHeaders` names the exceptions, the few that must stay readable on the hop
// to the relay; see the parameter list below.
do {
    let (data, response) = try await relayInstance().dataTask(with: request)

    if let httpResponse = response as? HTTPURLResponse {
        guard (200...299).contains(httpResponse.statusCode) else { return }
    }

    let json = try JSONSerialization.jsonObject(with: data)
    print("Response: \(json)")
} catch {
    print("Request failed: \(error.localizedDescription)")
}
```

### POST Request with JSON Body

```swift
var request = URLRequest(url: URL(string: "https://your-relay-server.com/users")!)
request.httpMethod = "POST"
request.addValue("application/json", forHTTPHeaderField: "Content-Type")
request.addValue("Bearer abc123", forHTTPHeaderField: "Authorization")

let userData = ["name": "John Doe", "email": "john@example.com"]
request.httpBody = try? JSONSerialization.data(withJSONObject: userData)

do {
    let (data, response) = try await relayInstance().dataTask(with: request)
    if let httpResponse = response as? HTTPURLResponse {
        print("Created user, status: \(httpResponse.statusCode)")
    }
} catch {
    print("Error: \(error.localizedDescription)")
}
```

**`dataTask` parameters:**

- **`with`** (`URLRequest`) — the request you already build (URL, method, headers, body)
- **`unencryptedHeaders`** (`[String]?`, defaults to `nil`) — header names to leave **unencrypted** on the hop to the relay, matched case-insensitively. Everything else is encrypted; `nil`/`[]` encrypts everything and is the right default. `["*"]` exposes every eligible header. `Content-Type`, `Content-Length`, `Host`, `X-MTE-Relay-Route` and `X-MTE-Relay-Client` are reserved and always encrypted — listing one throws. Exposing a header makes it readable by anything between your app and the relay, and the relay forwards it to your origin only if its operator allowed that name
- **`pathnamePrefix`** (`String?`, defaults to `nil`) — set this only if your relay is mounted under a path prefix rather than at the host root (`"relay"` for `https://api.example.com/relay`); otherwise omit it. The prefix is not encrypted and is not added to your request's own path

### Files & Server-Sent Events

- `relay.request(with:...)` — the streaming form of `dataTask`. Yields
  `RelayResponseEvent.response(HTTPURLResponse)` once, then `.chunk(Data)` as decrypted
  bytes arrive, then finishes; errors throw `RelayClientError` from the `for try await`,
  and leaving the loop early cancels the request. Use it when you want the status before
  the body is complete, or the body does not end. **Not** `openServerSentEventStream` —
  that one is for subscribing to an SSE endpoint with a delegate
- `relay.uploadFileStream(request:...)` / `relay.downloadFile(with:...)` — stream large files without buffering them in memory
- `RelayMultipartWriter` — optional. If the endpoint you are uploading to expects `multipart/form-data`, this writes the framing into the stream `uploadFileStream` hands your delegate, and gives you the matching `contentType` and `contentLength`. The relay imposes no body format; use this only if your endpoint wants multipart
- `relay.openServerSentEventStream(with:...)` / `relay.cancelServerSentEventStream(...)` —
  long-lived `text/event-stream` responses, delivered to `RelayServerSentEventDelegate`.
  Four things the delegate does not tell you: the data callback carries **raw bytes chunked
  by the network**, not one event per call (use the shipped `RelaySseParser` —
  `append(_:) -> [Event]`); an origin 404/500 **opens successfully** and carries its status
  on the result, so check it; an explicit cancel fires **no** `didComplete`; and the
  delegate is held **weakly**, so an unretained one silently receives nothing. The protocol
  has no error parameter — if you need typed errors, use `request(with:)`
- `relay.rePairwithRelayServer(relayServerUrlString:)` — deprecated in 5.4.0: the library repairs itself, so nothing needs to call it

See the GitHub README for full signatures and streaming examples.

## Adding it to an existing app

Only requests to your backend go through the relay. Requests to third-party APIs stay on
`URLSession`.

### URLSession

`dataTask(with:)` takes the `URLRequest` your app already builds and returns the same
`(Data, URLResponse)` pair as `URLSession.shared.data(for:)`:

```swift
// before
let (data, response) = try await URLSession.shared.data(for: request)
// after
let (data, response) = try await relayInstance().dataTask(with: request)
```

The status checks and decoding after it stay as they are. A backend 404 or 500 is still an
`HTTPURLResponse` with that status, not a thrown error.

### Alamofire

Alamofire always ends in a `URLSession`, so the relay goes in underneath it. Copy
[RelayURLProtocol.swift](https://relay.eclypses.com/skills/integrate-mte-relay-mobile/assets/RelayURLProtocol.swift)
into your app unchanged.

The file uses your app's `Relay` rather than creating one, because two instances for the same
relay host compete for the same stored pairs. Its setup closure is `@Sendable` and runs on
URLSession's threads, so whatever holds your `Relay` must be one shared instance that's safe to
call from any thread. Setup's `YourNetworkManager` isn't. A holder that guards the `Relay` with a
lock is, and it compiles in Swift 6 language mode, where an `actor` can't hand out a `Relay`
because `Relay` isn't `Sendable`:

```swift
import Foundation
import Relay

final class AppNetwork: @unchecked Sendable {
    static let shared = AppNetwork()
    private let lock = NSLock()
    private var relay: Relay?

    func relayInstance() async throws -> Relay {
        if let relay = lock.withLock({ relay }) { return relay }
        let created = try await Relay()   // for a client certificate, see below
        return lock.withLock {
            if let relay { return relay }  // a concurrent first call won; `created` never paired
            relay = created
            return created
        }
    }
}
```

Send every other backend call through `AppNetwork.shared.relayInstance()` too, in place of
Setup's private accessor, so the app has one `Relay`. If your relay requires a client
certificate, replace `Relay()` with `Relay(httpClient: URLSessionRelayHTTPClient(tls: tls))`, as
in [Client certificates](#client-certificates).

Once at startup, before the first request, such as in your `App`'s `init` or in
`application(_:didFinishLaunchingWithOptions:)`, tell the file where the `Relay` comes from:

```swift
RelayURLProtocol.useRelay { try await AppNetwork.shared.relayInstance() }
```

Then build each `Session` that talks to your backend from a configuration that carries it:

```swift
import Alamofire

enum Backend {
    static func relayConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.af.default
        configuration.protocolClasses = [RelayURLProtocol.self]
        return configuration
    }

    // AuthInterceptor and NetworkLogger stand for your existing interceptor and event monitor.
    static let session = Session(configuration: relayConfiguration(),
                                 interceptor: AuthInterceptor(), eventMonitors: [NetworkLogger()])
}
```

Then point the base URL at the relay. Routers, `RequestInterceptor`s, `.validate()`,
serializers, event monitors and `AFError` handling stay as they are, because they all sit above
the session. Headers on the configuration, Alamofire's defaults included, travel with each
request.

- A request on a relay session before `useRelay` fails with a message that says so.
- Register it on **every** `Session` that reaches your backend. A token-refresh session inside an
  interceptor is the usual one to miss, and it carries credentials.
- Leave `AF` and any `Session` for third-party APIs alone. The protocol takes every request on a
  session it is registered on, so a third-party request there fails at pairing.
- Request bodies are buffered in memory, up to the relay's `maxRequestBodyBytes`.
  `uploadProgress` does not fire, and responses are not cached. For large files and server-sent
  events, use Relay's own methods; see [Files & Server-Sent Events](#files--server-sent-events).
- The session's timeout settings don't apply to relayed requests; see [Timeouts](#timeouts).
- The file sends without `pathnamePrefix` or `unencryptedHeaders`. For a relay mounted under a
  path, or a header that must stay unencrypted, send those requests with `dataTask(with:)`.
- One `Relay` serves concurrent requests from any thread.
- A transport failure arrives as `AFError.sessionTaskFailed` wrapping an `NSError` whose
  `NSUnderlyingErrorKey` is the `RelayClientError`, not as a `URLError`.

The same file works for other clients built on a `URLSessionConfiguration`, such as Moya, Apollo
and image loaders.

### Many call sites

An app that calls `URLSession.shared` directly needs each backend call moved. Search for all of
them, not just the base URL: `dataTask`, `uploadTask`, `data(for:)`, `bytes(for:)`, private
`URLSession(configuration:)` instances, and URLs written out in full.

- **Completion handlers:** add one small shared client that mirrors the calls your services make,
  wrap each call in a `Task`, and call the handler from there on the queue your app expects, so no
  service changes shape. When several calls can race its first use, hold the `Relay` behind a lock, like
  the `AppNetwork` holder under Alamofire.
- **`uploadTask(with:from:)`:** set the data as `httpBody` and use `dataTask(with:)`.
- **`bytes(for:)` and other streams:** `dataTask` buffers the whole response, so a live feed would
  arrive all at once. Use `request(with:)` and handle each `.chunk`.

### Timeouts

`URLRequest.timeoutInterval` is not applied. If your app relies on a short timeout for one call,
enforce it around the call, by racing it against a sleeping task and cancelling. Session-wide
values go in the configuration you pass to `URLSessionRelayHTTPClient(configuration:)`. The relay
also reports `maxRequestSeconds` in discovery and ends a buffered request that runs longer.

## Size limits

The relay advertises a maximum request body and **applies it to streamed uploads as well as
buffered ones**. Earlier releases exempted streams; frame v2 has no such exemption.

```swift
do {
    let (data, response) = try await relayInstance().uploadFileStream(request: request)
} catch RelayClientError.requestTooLarge(let size, let limit, _) {
    // Nothing was sent. Both numbers come from the relay's own advertisement.
    print("\(size) bytes exceeds this relay's \(limit) byte cap")
}
```

The client refuses before sending because the alternative is worse: past the cap the relay
stops reading while the upload keeps writing, so the request hangs until a timeout instead of
failing. It does **not** make large uploads work — that needs `MAX_REQUEST_BODY_MIB` raised on
the relay, which is a server-side decision.

Read a relay's own limit from `maxRequestBodyBytes` in its discovery document:

```
GET https://your-relay-server.com/api/mte-relay?frameVersions=2
```

`frameVersions` is mandatory; omitting it identifies you as a pre-version-2 SDK and the relay
answers **478**.

## Client certificates

If your relay requires a client certificate, build the transport with it. The identity is
presented only when the server asks for one.

```swift
let tls = RelayTLSOptions(
    clientIdentity: try RelayClientIdentity.pkcs12(p12Data, password: p12Password),
    trustedCertificates: [relayCA])   // nil uses the system's trust
let relay = try await Relay(httpClient: URLSessionRelayHTTPClient(tls: tls))

// Later: a renewed certificate reaches the next connection.
try await relay.setClientIdentity(try RelayClientIdentity.pkcs12(renewedData, password: p12Password))
```

`RelayClientIdentity.keychain(label:)` reads an identity from your app's keychain before every
call instead. Export PKCS#12 with `-certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1` so
iOS 16 and 17 can read it. A refused certificate throws
`RelayClientError.clientCertificateRefused(reason:message:)`, an unreadable identity
`clientIdentityUnavailable`, and an untrusted server `serverCertificateUntrusted`. After a refusal
the relay stops its background traffic to that server until a call gets an answer or the identity
changes. See the README section "Client certificates (mutual TLS)".

A relay whose certificate comes from a private CA also needs an App Transport Security exception
for its host in your app target's `Info.plist`, or requests fail with "A TLS error caused the
secure connection to fail". ATS exempts `localhost`, so a relay on your Mac reached from the
Simulator works without the exception; a device, or any other host name, needs it.

```xml
<key>NSAppTransportSecurity</key>
<dict>
  <key>NSExceptionDomains</key>
  <dict>
    <key>your-relay-server.com</key>
    <dict>
      <key>NSExceptionAllowsInsecureHTTPLoads</key>
      <true/>
    </dict>
  </dict>
</dict>
```

The key is the host alone. The connection stays HTTPS, and the client still trusts only
`trustedCertificates` for that host.

## Error Handling

Request methods throw `RelayClientError` (which conforms to `LocalizedError`, so `error.localizedDescription` is always meaningful). Match specific cases when you need to react:

```swift
do {
    let (data, response) = try await relayInstance().dataTask(with: request)
    // ...
} catch let error as RelayClientError {
    switch error {
    case .pairingFailed(let reason):
        print("Pairing failed: \(reason)")
    case .networkFailure, .underlying:
        print("Network failure — check connectivity / relay server")
    case .requestTooLarge(let size, let limit, _):
        print("\(size) bytes exceeds this relay's \(limit) byte cap; nothing was sent")
    case .clientCertificateRefused(let reason, let message):
        print("Certificate refused (\(reason)): \(message)")
    default:
        print("Relay error: \(error.localizedDescription)")
    }
} catch {
    print("Unexpected error: \(error.localizedDescription)")
}
```

| Case | Meaning | Usual handling |
|---|---|---|
| `underlying(_)` | Offline, DNS or TLS: URLSession's error, as text | As you handle a `URLError` today |
| `networkFailure` | The connection ended with neither a response nor an error | As above |
| `relayStatus(code, reason)` | The relay itself refused, such as `relayStatus(481, "body_too_large")` | Show or log it; it is not your backend's answer |
| `relayRejectedRequest(statusCode:)` | Something in front of the relay answered, such as a proxy's 413 | As above |
| `pairReplaced(code)`, `fullRepairSuccess(code)` | The library recovered its pairing with the relay, but this request was **not** delivered | Your app decides whether to send it again; the library never does |
| `pairReplaceFailed(code)`, `fullRepairCatastrophic(code)` | Recovery failed | Check that the relay is reachable |
| `requestTooLarge(sizeBytes:limitBytes:measuring:)` | The body is over the relay's `maxRequestBodyBytes`; nothing was sent | Tell the user; the limit is set on the relay |
| `pairingFailed(_)` | The first contact with the relay failed. Its message says why: often the device is offline, sometimes the relay is misconfigured | Read the message before calling it a configuration error |
| `incompatibleRelay(_)` | A setup problem | A configuration error, not a network condition |

If your app maps `URLError` to its own error type in one place, map `RelayClientError` there
too.

## API Reference

See the **[complete documentation on GitHub](https://github.com/Eclypses/mte-relay-client-ios)** for full details. Key types:

- **`Relay`**: main interface
  - `init(httpClient:) async throws`: pairs lazily on first request. `httpClient` defaults to `URLSessionRelayHTTPClient()`, so `Relay()` is a complete call
  - `dataTask(with:unencryptedHeaders:pathnamePrefix:) async throws -> (Data, URLResponse)` — buffered. Everything except `with` has a default, so `dataTask(with: request)` is a complete call
  - `request(with:unencryptedHeaders:pathnamePrefix:) -> AsyncThrowingStream<RelayResponseEvent, Error>` — streamed
  - `uploadFileStream(request:...)` · `downloadFile(with:...)`
  - `openServerSentEventStream(with:...)` · `cancelServerSentEventStream(...)`
  - `rePairwithRelayServer(relayServerUrlString:)` (deprecated; the library repairs itself)
  - `setClientIdentity(_:) async throws`: change the client certificate; needs `URLSessionRelayHTTPClient(configuration:tls:)`
- **`RelayClientError`**: customer-facing `LocalizedError` (e.g. `pairingFailed`, `networkFailure`, `requestTooLarge`, `incompatibleRelay`, `relayStatus`, `operationCancelled`, `clientCertificateRefused`, `clientIdentityUnavailable`, `serverCertificateUntrusted`, …)

## Support

**Email:** [customer_support@eclypses.com](mailto:customer_support@eclypses.com)  
**Web:** [www.eclypses.com](https://www.eclypses.com)

## Additional Resources

- **[GitHub Repository](https://github.com/Eclypses/mte-relay-client-ios)** – Complete documentation with examples
- **[Release Notes](https://github.com/Eclypses/mte-relay-client-ios/releases)** – Latest updates and changes

---

**All trademarks of Eclypses Inc.** may not be used without Eclypses Inc.'s prior written consent.
