<center>
<img src="Eclypses.png" style="width:50%;"/>
</center>

<div align="center" style="font-size:40pt; font-weight:900; font-family:arial; margin-top:50px;" >
MTE Relay Mobile Client  
Swift Package</div>


## Introduction
This Swift Package provides the Eclypses MTE Relay Mobile Client for iOS. It enables secure, encrypted HTTP(S) communication between your iOS app and your backend via an MTE Relay server. You must have licensed access to an MTE Relay server instance. [More Info](https://eclypses.com/mte-technology/amazon-web-services-aws/)

**Purpose of MTE Relay:**
- Securely relay HTTP requests to your server
- Protect sensitive headers and data with MTE encryption
- Stream large files efficiently without loading them into memory

## Quick Links

🚀 **[Quick-start on the Eclypses doc site](https://relay.eclypses.com/docs/mte-relay-server/client-libraries/iOS)** - install and integrate in a few minutes

💡 This README provides comprehensive reference documentation with detailed examples suitable for developers at all experience levels. If you're already familiar with Swift async/await and MTE concepts, the quick-start above is the faster path.

## The whole integration, at a glance

Everything below is expanded on later; this is the shape of it, so you know what
you are working towards. Three changes, and your request-building and
response-handling code is untouched.

```swift
// 1. Add the package — product `Relay`, from 5.4.1.       → Installation
import Relay

// 2. Create one Relay. Pairing happens on its own
//    with the first request.                              → Setup
let relay = try await Relay()

// 3. Point the request at your relay server instead of the
//    origin, and swap the one call.                       → Usage
//    Before:  let (data, response) = try await URLSession.shared.data(for: request)
let (data, response) = try await relay.dataTask(with: request)
```

`dataTask` returns the same `(Data, URLResponse)` `URLSession` would have, with
the origin's status code and body, so your existing decoding and error handling
carry over unchanged.

**You do not need any delegates for this.** The library defines four delegate
protocols, but they exist for streaming uploads, downloads and SSE. A `dataTask`
integration requires none of them — see
[Which Delegates Do I Need?](#summary-which-delegates-do-i-need) if you later add
file transfer or event streams.

Three things worth knowing before you start. **`Relay()` is `async throws`**, so
whatever constructs it becomes async too — that ripple is usually the largest
part of the change. **Your app must be code-signed**, because Relay keeps a
small host record in the keychain. And **the thing that holds your `Relay` has to be a
reference type**: one `Relay` is reused across requests, and a `struct` cannot cache it
from a non-`mutating` async method. If your network layer is a `struct` today, making it
a `final class` is part of the change — and it alters value semantics for everything
holding it, so a `@State var client = APIClient()` that used to be a fresh copy per view
now shares one instance.

## Prerequisites

- **iOS 16.0 or later** - Required by the package platform target
- **Swift 5.7 or later** - Needed for modern async/await support used throughout the API
- **Xcode 14.0 or later** - For iOS 16 and Swift 5.7 toolchain compatibility
- **MTE core 4.2.1** (via `mte-client-ios`) - Provided automatically as a Swift Package dependency; no separate download is required. SPM resolves it when you add `Relay`
- **Access to a licensed MTE Relay server instance** - This client library communicates with an MTE Relay server that handles the encryption/decryption. You need only its URL: no key, credential or configuration file
- **A code-signed app** - Relay stores a small host record (the relay's URL and your client id) in the keychain, so the app must be code-signed. Ad-hoc signing is enough and **no entitlements file is required**. Xcode does this by default; a generated or CI project that disables signing will build fine and then fail on the *first request* with a keychain error. In XcodeGen that means:

  ```yaml
  settings:
    base:
      CODE_SIGNING_ALLOWED: YES
      CODE_SIGN_IDENTITY: "-"      # ad-hoc
  ```

  Pair state itself is *not* persisted

## Installation

### Swift Package Manager (Recommended)

1. In Xcode, go to **File > Add Package Dependencies...**
2. Enter the package URL: `https://github.com/Eclypses/mte-relay-client-ios.git`
3. Choose **Up to Next Major Version**, starting from `5.4.1`
4. Click **Add Package**
5. Add the **`Relay`** library product to your app target
6. Click **Add Package** again to confirm

#### If you received the package as a local drop

A pre-release or an internally distributed build arrives as a directory rather than a
URL. Declare it by path — everything else in this README is unchanged, including the
product name you depend on:

```swift
// Package.swift
dependencies: [ .package(path: "../mte-relay-client-ios") ]
```

```yaml
# XcodeGen project.yml — both halves are required
packages:
  Relay:                                  # your key; anything you like
    path: ../mte-relay-client-ios         # relative to this project.yml
targets:
  YourApp:
    dependencies:
      - package: Relay                    # the key above, not the package identity
        product: Relay                    # the library product, always "Relay"
```

Declaring the package without attaching the product to a target builds cleanly and
leaves `import Relay` unresolved — see the note on keys versus identities below.

#### Declaring it in a manifest instead

The steps above are for Xcode's UI. If your project is generated (XcodeGen,
Tuist, CI) or you are adding Relay to a Swift package, declare it directly:

```swift
// Package.swift
dependencies: [
    .package(url: "https://github.com/Eclypses/mte-relay-client-ios.git", from: "5.4.1")
],
targets: [
    .target(
        name: "YourTarget",
        dependencies: [
            .product(name: "Relay", package: "mte-relay-client-ios")
        ]
    )
]
```

```yaml
# XcodeGen project.yml
packages:
  mte-relay-client-ios:
    url: https://github.com/Eclypses/mte-relay-client-ios.git
    from: "5.4.1"
targets:
  YourApp:
    dependencies:
      - package: mte-relay-client-ios
        product: Relay
```

The library product you depend on is `Relay`; the package it comes from is
`mte-relay-client-ios`. They differ, and both are required.

In `Package.swift`, `package:` is the package *identity* — the last path component of
the URL. In XcodeGen, `package:` is the **key you used under `packages:`**, which is
free to be anything; it matches the identity above only because the example names it
that way. If you declare the package under a different key — for a local path drop, say
— reference that key, not the identity:

```yaml
packages:
  Relay:                                  # your key
    path: ../mte-relay-client-ios
targets:
  YourApp:
    dependencies:
      - package: Relay                    # the key, not the identity
        product: Relay
```

**Common SPM Issues:**
- **"Package resolution failed"** - Make sure you have a stable internet connection and GitHub is accessible
- **"Failed to clone repository"** - Verify you have access to the repository (some versions may be private)
- **Build errors after adding package** - Try **Product > Clean Build Folder** (Cmd+Shift+K) and rebuild

## Setup

### Step 1: Configure Your MTE Relay Server

**Important:**
Before using this client library, ensure your MTE Relay server is set up and configured to receive encrypted requests from your iOS app. The server handles the decryption and forwards requests to your actual backend API.

The MTE Relay server acts as a secure intermediary — it receives encrypted requests from your iOS app, decrypts them, and forwards them to your backend API endpoint.

**Your paths do not change.** Point the request at the relay's host instead of your
origin's and leave the rest of the URL alone: a request to `https://your-relay-server.com/api/users/123`
reaches your origin as `/api/users/123`, query string included. The method, headers and
body travel through unchanged too, which is why the request you already build needs no
edits beyond the host.

### Step 2: Import the Module

In any Swift file where you'll use Relay, add the import statement:

```swift
import Relay
```

### Step 3: Create a Relay Instance

The `Relay` class is your main interface to the library. Here's a complete example of setting it up in a typical iOS app:

```swift
import Foundation
import Relay

final class YourNetworkManager {
    /// The relay server your requests are addressed to.
    ///
    /// Note this is *not* passed to `Relay()`. Relay works out which host to pair
    /// with from the URL of each `URLRequest` you hand it, so the relay server URL
    /// belongs in the requests you build — nowhere else.
    private let relayServerUrl = URL(string: "https://your-relay-server.com")!

    private var relay: Relay?

    /// `Relay()` is `async throws`, so create it on first use rather than in an
    /// initializer. See "Where to create it" below — this choice is the difference
    /// between changing one file and changing several.
    private func relayInstance() async throws -> Relay {
        if let relay { return relay }
        // Pairing happens automatically on the first request.
        let relay = try await Relay()
        self.relay = relay
        return relay
    }

    func login(email: String, password: String) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: relayServerUrl.appendingPathComponent("api/login"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["email": email, "password": password])

        return try await relayInstance().dataTask(with: request)
    }
}
```

**Where to create it.** `Relay()` is `async throws`, and where you call it decides
how far that ripples:

- **On first use, as above.** The `async` is absorbed by a function that was
  already `async`, so callers and views are untouched. Recommended. Note this
  requires a **reference type** — caching the Relay means mutating stored state,
  which a `struct` cannot do from a non-`mutating` async method. If your network
  layer is currently a struct, make it a `final class`; that is usually the only
  structural change the integration asks for.
- **In an initializer.** Your initializer becomes `async throws` too, and so does
  every place that constructs it — in SwiftUI that usually means holding the
  object as optional `@State`, building it in `.task`, and handling the window
  where it does not exist yet. That is a larger change for no benefit unless you
  genuinely need the Relay to exist before the first request.

Reuse one `Relay` rather than creating one per request: it holds the pairs
established with each host, and discarding it discards them.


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
in [Client certificates](#client-certificates-mutual-tls).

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
  events, use Relay's own methods; see [Files & Server-Sent Events](#file-upload-streaming).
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

## Usage

The request methods are asynchronous and throw: use `try await` at each call site (`for try await` over `request(with:)`'s stream), and handle errors with `do/catch`.

### Making Secure HTTP Requests

Once you've set up your `Relay` instance, use it to make secure requests. The library automatically encrypts your data, sends it through the MTE Relay server, and decrypts the response.

**Important:** When creating your `URLRequest`, use your **MTE Relay server URL** (not your actual backend API URL). The MTE Relay server will decrypt your request and forward it to your actual backend.

#### Basic Example — GET Request

```swift
import Foundation

var request = URLRequest(url: URL(string: "https://your-relay-server.com/api/users/123")!)
request.httpMethod = "GET"
request.addValue("application/json", forHTTPHeaderField: "Accept")
request.addValue("Bearer abc123", forHTTPHeaderField: "Authorization")

// Every header is encrypted by default, so this needs no configuration.
// Name a header in `unencryptedHeaders` only when something between your app
// and the relay must read it — see "Header encryption" below.
do {
    // `relayInstance()` is the accessor from Setup above; `relay` is not in scope on
    // its own, because the property that holds it is optional until first use.
    let relay = try await relayInstance()
    let (data, response) = try await relay.dataTask(with: request)

    if let httpResponse = response as? HTTPURLResponse {
        print("Status code: \(httpResponse.statusCode)")
        guard (200...299).contains(httpResponse.statusCode) else { return }
    }

    let json = try JSONSerialization.jsonObject(with: data)
    print("Response: \(json)")
} catch {
    print("Request failed: \(error.localizedDescription)")
}
```

#### POST Request with JSON Body

```swift
var request = URLRequest(url: URL(string: "https://your-relay-server.com/users")!)
request.httpMethod = "POST"
request.addValue("application/json", forHTTPHeaderField: "Content-Type")
request.addValue("Bearer abc123", forHTTPHeaderField: "Authorization")

let userData = ["name": "John Doe", "email": "john@example.com"]
request.httpBody = try? JSONSerialization.data(withJSONObject: userData)

do {
    let relay = try await relayInstance()
    let (data, response) = try await relay.dataTask(with: request)
    if let httpResponse = response as? HTTPURLResponse {
        print("Created user, status: \(httpResponse.statusCode)")
    }
} catch {
    print("Error: \(error.localizedDescription)")
}
```

**Parameter Details:**

- **`with`** (`URLRequest`) - Your standard URLRequest configured with URL, method, headers, and body
- **`unencryptedHeaders`** (`[String]?`) - Header names to leave **unencrypted**, matched case-insensitively. Every other header is encrypted. `nil` or `[]` encrypts everything, and is the right default. Naming a header exposes its value to anything between your app and the relay — see "Header encryption" below
- **`pathnamePrefix`** (`String?`) - The path the relay is mounted under, when a proxy serves it below the root; `nil` when it is at the root, which is usual. See [Relay mounted under a path](#relay-mounted-under-a-path)
- **Returns** - `(Data, URLResponse)` on success. The response's `url` is the URL you requested, as it would be without the relay
- **Throws** - `RelayClientError` on failure

### Relay mounted under a path

When a reverse proxy publishes the relay below the root of a host — at
`https://api.example.com/relay` rather than `https://relay.example.com` — pass that path as
`pathnamePrefix` (`"relay"`; leading and trailing slashes do not matter). The library sends the
framed request to `https://api.example.com/relay/` and authenticates, pairs and keeps alive at
`https://api.example.com/relay/api/...`, and the proxy strips the prefix before the relay sees
the request.

The prefix is not encrypted, because the proxy routes on it, and it is **not** added to your
request's own path: a request for `https://api.example.com/users/42` reaches your origin as
`/users/42`. Each prefix is its own relay to the library, with its own client id, pairs and
settings, so pass the same prefix to `adjustRelaySettings`,
`relaySettings`, `cancelServerSentEventStream` and `cancelStreamingOperations`.

### Streaming a response instead of buffering it

`dataTask` waits for the whole body. When you want the status and headers as soon as
they are known, or the body does not end — a long-lived `text/event-stream`, a large
download you process as it lands — use `request(with:)` instead. It hands you events as
they arrive:

```swift
for try await event in try await relayInstance().request(with: request) {
    switch event {
    case .response(let http): print("status \(http.statusCode)")
    case .chunk(let data):    handle(data)
    }
}
```

`dataTask` is this call with the chunks collected for you, so anything one can send the
other can. The trade is that accumulating the body becomes yours.

**This is not `openServerSentEventStream`.** That call is for subscribing to an SSE
endpoint with a delegate, and it is the wrong tool for an ordinary POST whose response
you want incrementally. If you are reaching for "streaming" and your request has a body
and an end, `request(with:)` is the one you want.

Full contract, including cancellation and error handling:
[`request(with:unencryptedHeaders:pathnamePrefix:)`](#requestwithunencryptedheaderspathnameprefix---asyncthrowingstreamrelayresponseevent-error).

### Header encryption

**Every header you set is encrypted by default.** There is nothing to configure for
that, and it is the right choice for almost every request.

`unencryptedHeaders` names the exceptions — headers that must travel as ordinary HTTP
headers on the hop from your app to the relay, so that infrastructure sitting between
the two can read them:

```swift
let (data, response) = try await relay.dataTask(
    with: request,
    unencryptedHeaders: ["traceparent"]   // a tracing collector must see this
)
```

Typical reasons to expose a header: distributed tracing (`traceparent`,
`X-Request-Id`), an API gateway in front of the relay that authenticates before
forwarding, or a load balancer routing on a tenant header. If the only thing that
reads a header is your origin, leave it encrypted — the relay decrypts and forwards
it either way.

**`["*"]` exposes every eligible header.** It is a debugging tool, not a
configuration. It does not disable encryption: the body, the request path, and the
reserved headers below stay encrypted.

#### Reserved names

These are always encrypted, and listing one throws:

| Name | Why |
|---|---|
| `Content-Type` | The relay hop carries `application/octet-stream` describing the frame. Yours describes a different message, so it travels encrypted and the relay applies it to the origin request. |
| `Content-Length` | The origin's body is rebuilt by the relay from the decrypted frame, so its length is that body's length, not yours. |
| `Host` | The relay replaces it for the origin request. A plain one would also aim the relay hop at the wrong vhost. |
| `X-MTE-Relay-Route` | Carries this client's id, the same on every call, so a load balancer can keep a client on one replica. The library sets it. |
| `X-MTE-Relay-Client` | Marks a request as coming from a relay acting as a client. A relay that sees it skips the cookie merge for that request, so setting it would silently cost you cookie forwarding. |

#### Validation

`unencryptedHeaders` is a security instruction, so a list that cannot be honoured
throws rather than being quietly ignored — before any pairing or network call:

- an empty or whitespace-only name
- `"*"` alongside any other entry
- a name containing characters RFC 7230 does not allow in a header name
- a reserved name from the table above

Naming a header the request does not actually set is **not** an error; it simply has
no effect.

#### Two things to know before you rely on this

**Listing a header does not guarantee the origin receives it.** The relay forwards
plain headers only for names its operator has allowed for your domain, and that list
is empty by default. If you do not run the relay yourself, coordinate with whoever
does — otherwise the header travels in the clear and still never arrives.

**An exposed header is readable and writable by anything on the path.** Plain headers
are protected only by TLS on the hop to the relay, so any TLS-terminating proxy or
load balancer in front of it can read or alter them. Encrypted headers cannot be
touched, and on a name collision the server takes the encrypted value. Never expose
`Authorization`, session identifiers, or anything else your origin treats as a
secret.

### Cookies

Cookies are **on by default** and need no setup. Every relay call — verifying the server,
pairing, and each request — goes through one `URLSession` configuration, so they all share
one cookie store.

Two things depend on it:

- **Load balancer affinity.** A relay running as several replicas is usually fronted by a
  load balancer that pins each client with a cookie (`AWSALB`,
  `ApplicationGatewayAffinity`). It is set when the client first talks to the relay and has
  to come back on the pairing request that follows. Without that, requests scatter across
  replicas and the relay serves pair state from Redis or fails with a 562.
- **Cookie-authenticated origins.** With `forward_browser_cookies` enabled on your domain
  (the default), the relay passes the cookie upstream and moves the origin's `Set-Cookie`
  onto the real HTTP response, where the cookie store picks it up. A session cookie set by
  your origin flows through the relay without your code touching it. With it disabled,
  `Set-Cookie` stays inside the encrypted response and reaches your code as an ordinary
  response header (repeated cookies comma-joined, which `HTTPCookie.cookies(
  withResponseHeaderFields:for:)` splits back apart).

By default the relay keeps its **own in-memory cookie store**, separate from
`HTTPCookieStorage.shared` and never written to disk — relay cookies stay out of your app's
other traffic. To change any of that, supply a `URLSessionConfiguration`:

```swift
// Share cookies with the rest of your app
let relay = try await Relay(
    httpClient: URLSessionRelayHTTPClient(configuration: .default))

// Send no cookies at all
let configuration = URLSessionConfiguration.ephemeral
configuration.httpShouldSetCookies = false
let relay = try await Relay(
    httpClient: URLSessionRelayHTTPClient(configuration: configuration))
```

There is deliberately **no `cookiesEnabled` flag**. `httpShouldSetCookies` already says
exactly that, and a second way to say the same thing could only disagree with the first.

> ⚠️ Turn cookies off only if you know your relay is single-replica and your origin does not
> authenticate with cookies.

A `Cookie` header you set yourself on a request is treated like any other caller header:
encrypted into the frame by default, and it takes precedence at the server over the one on
the hop. That is a deliberate choice you are making — let the cookie store handle the hop.

### Client certificates (mutual TLS)

A relay can require a client certificate on its listener or on a host. Build the transport with
`RelayTLSOptions` and the relay presents the identity on every connection it opens: discovery,
pairing, keep-alive, requests, event streams, uploads and downloads. It is presented only when the
server asks, so the same client works against relays that do not.

```swift
let p12 = try Data(contentsOf: Bundle.main.url(forResource: "client", withExtension: "p12")!)
let ca = SecCertificateCreateWithData(nil, try Data(contentsOf: caURL) as CFData)!

let tls = RelayTLSOptions(
    clientIdentity: try RelayClientIdentity.pkcs12(p12, password: "secret"),
    trustedCertificates: [ca])   // nil uses the system's trust
let relay = try await Relay(httpClient: URLSessionRelayHTTPClient(tls: tls))
```

`URLSessionRelayHTTPClient(configuration:tls:)` also takes your `URLSessionConfiguration`. With TLS
options every call and every streaming operation gets its own `URLSession`, so a changed identity
reaches the next connection. Each call then opens a new connection with a full TLS handshake, which
costs time on every request, so pass TLS options only to reach a relay that needs them.

**Identities.** Three sources:

| Source | Use |
| --- | --- |
| `RelayClientIdentity.pkcs12(_:password:)` | A PKCS#12 file's bytes. Read at once; a bad file throws `invalidConfiguration` with the reason |
| `RelayClientIdentity.keychain(label:accessGroup:)` | A `kSecClassIdentity` item with this `kSecAttrLabel`, read again before every call, so a renewed certificate stored under the same label needs no code |
| `RelayClientIdentity.identity(_:certificates:)` | A `SecIdentity` you already hold, with its intermediates (leave the leaf out) |

A keychain label is looked up in your app's own access groups only. Identities installed by a
configuration profile live in Apple's access group, which apps cannot read; ship the identity as
PKCS#12, or store it yourself with `SecItemAdd`.

**PKCS#12 format.** iOS 18 reads the OpenSSL 3 default (PBES2, AES-256-CBC, SHA-256 MAC); iOS 16 and
17 may not. This export loads on every supported version:

```bash
openssl pkcs12 -export -in client.crt -inkey client.key -certfile ca.crt -name client \
  -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1 -out client.p12
```

**Trust.** `trustedCertificates` set and not empty makes those certificates the only anchors for
relay hosts. Nil or empty uses the system's trust. A server certificate that fails the check,
including a host name that does not match it, is `serverCertificateUntrusted`. The trusted
certificates are fixed for the client's life.

**App Transport Security.** A relay whose certificate comes from a private CA also needs an App
Transport Security exception for its host in the app target's `Info.plist`. ATS checks the
certificate against the system's trust before the client's own check runs, so without the exception
requests fail with `pairingFailed` and "A TLS error caused the secure connection to fail", not
`serverCertificateUntrusted`. ATS exempts `localhost`, so a relay on your Mac reached from the
Simulator works without the exception; a device, or any other host name, needs it. A test run by
`swift test` has no ATS either.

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

The key is the host alone, without scheme, port or path. If `NSAppTransportSecurity` is already
there, add the host under its `NSExceptionDomains`. The exception lifts ATS's checks for that host
only, which also lets the app use plain `http` there; the connection to the relay stays HTTPS, and
the client still trusts only `trustedCertificates` for it.

**Changing the identity.** `try await relay.setClientIdentity(nextIdentity)` sets, replaces or
removes it (pass `nil`). Requests in flight finish on their own connections; the next connection
presents the new identity. The relay binds its session to the certificate, so each relay host
pairs again before its next request and no request fails for the change. iOS may resume an earlier
TLS session to the same server instead of a full handshake; a resumed connection carries the
identity of the session it resumes, so the new identity takes effect at the next full handshake.
`setClientIdentity` throws `invalidConfiguration` on a relay built without TLS options.

**Errors.** Three `RelayClientError` cases:

| Case | When |
| --- | --- |
| `clientCertificateRefused(reason:message:)` | The server refused the certificate or wanted one. `reason` is `client_cert_required` (none presented where one is required), `client_cert_forbidden` (not allowed on this host) or `authz_revoked` (revoked while connected), which the relay answers with HTTP 484, or `handshake_refused`, which the client concludes when the server ends the TLS handshake after asking for a certificate |
| `clientIdentityUnavailable(String)` | The identity is set but could not be read: the keychain item is gone, or the device is locked and the item is readable only while unlocked. Nothing was sent; the next call tries again |
| `serverCertificateUntrusted(String)` | The server's certificate failed the trust check |

A connection that fails before any response within 10 seconds of the server's certificate request
is reported as `handshake_refused`; a network drop at that moment reads the same. Timeouts,
cancels and offline errors (`-1009`, `-1018`, `-1020`) never are.

After `clientCertificateRefused` or `serverCertificateUntrusted` the relay sends nothing to that
server on its own: no keep-alive, no background pairing, no replacement pair. Your next call is
tried once. The first call that gets an answer from the relay, or `setClientIdentity`, ends that
state. Retrying with the same identity fails the same way, so ask the user or rotate the identity
instead of looping.

Code that switches exhaustively over `RelayClientError` needs the three new cases, and code that
matched `relayStatus(484, _)` for these reasons now gets `clientCertificateRefused`.

### Size limits

The relay advertises a maximum request body, and **frame v2 applies it to streamed uploads as
well as ordinary ones**. This is the behaviour most likely to surprise you when moving from an
earlier release.

Previously a streamed upload set a flag that told the relay to pipe the body upstream without
buffering, so the cap did not apply and a file of any size went through. There is no such flag
now: the relay measures the whole body and refuses anything past the cap.

The client makes the relay's own comparison before sending anything: your body (or a streamed
upload's declared `Content-Length`) against the cap. A body exactly at the cap is sent; one
byte over is refused without being uploaded. Encryption makes what goes on the wire slightly
larger, but the relay counts the plaintext, so that overhead never decides it.

You get an error instead of a hang:

```swift
do {
    let (data, response) = try await relay.uploadFileStream(request: request)
} catch RelayClientError.requestTooLarge(let size, let limit, _) {
    // Nothing was sent. Both numbers come from the relay's own advertisement.
    print("\(size) bytes exceeds this relay's \(limit) byte cap")
}
```

Why the client checks rather than letting the relay answer: past the cap the relay stops
reading while your upload keeps writing, so the request hangs until a timeout rather than
failing. Checking the declared `Content-Length` up front turns that into a message.

**This does not make large uploads work.** If your app needs to send files bigger than the
cap, the relay's `MAX_REQUEST_BODY_MIB` has to be raised — a server-side deployment decision
you cannot make from the client. Ask whoever runs your relay.

To find the cap a given relay enforces, read `maxRequestBodyBytes` from its discovery
document:

```
GET https://your-relay-server.com/api/mte-relay?frameVersions=2
```

`frameVersions` is required. Omitting it is how a pre-version-2 SDK identifies itself, and the
relay answers **478** rather than a discovery document.

### File Upload (Streaming)

For uploading files, especially large ones, use the streaming upload API. File bytes are sourced from `relayStreamDelegate` and encrypted a block at a time — the file is never loaded entirely into memory, whatever its size. Note that the relay still caps how large a body it will accept; see [Size limits](#size-limits).

**When to use streaming vs regular requests:**
- **Use streaming** for files larger than a few MB, video uploads, or when you want progress tracking
- **Use regular `dataTask`** for small payloads (JSON, small images under 1–2 MB)

**Requirements:**
- Set `relay.relayStreamDelegate` before calling `uploadFileStream`
- The `URLRequest` must include a positive `Content-Length` header matching the exact total unencrypted byte count

#### Streaming Upload Example

```swift
import Foundation
import Relay

class FileUploadManager: RelayStreamDelegate,
                         RelayStreamResponseDelegate,
                         RelayStreamCompletionDelegate {

    var relay: Relay!
    private var writer: RelayMultipartWriter?

    init(relay: Relay) {
        self.relay = relay
        relay.relayStreamDelegate = self
        relay.relayStreamResponseDelegate = self
        relay.relayStreamCompletionDelegate = self
    }

    func uploadStreamedFile(at fileURL: URL) async throws {
        // Only needed if your endpoint expects multipart/form-data. The relay
        // imposes no body format — write whatever your endpoint accepts.
        let writer = try RelayMultipartWriter(fileURL: fileURL)
        self.writer = writer

        var request = URLRequest(url: URL(string: "https://your-relay-server.com/upload")!)
        request.httpMethod = "POST"
        request.setValue(writer.contentType, forHTTPHeaderField: "Content-Type")
        // Must be the exact total unencrypted byte count, framing included.
        // The writer computes it so the two cannot disagree.
        request.setValue(String(writer.contentLength), forHTTPHeaderField: "Content-Length")

        let (_, _) = try await relay.uploadFileStream(request: request)
    }

    // MARK: - RelayStreamDelegate

    // Called by the Relay to request bytes. Write the complete request body to
    // outputStream; the Relay chunks and encrypts it as you write.
    func getRequestBodyStream(outputStream: OutputStream) {
        try? writer?.write(to: outputStream)
    }

    // MARK: - RelayStreamCompletionDelegate

    func streamCompletionPercentage(from relayServerUrl: String,
                                    bytesCompleted: Double,
                                    totalBytes: Double) {
        let percentage = (bytesCompleted / totalBytes) * 100
        DispatchQueue.main.async {
            // Update progress bar, label, etc.
        }
    }

    // MARK: - RelayStreamResponseDelegate

    func relayStreamResponse(from relayServerUrl: String,
                              data: Data?,
                              response: URLResponse?,
                              error: Error?) {
        if let error = error {
            print("Upload failed: \(error.localizedDescription)")
            return
        }
        if let httpResponse = response as? HTTPURLResponse,
           (200...299).contains(httpResponse.statusCode) {
            print("Upload successful")
        }
    }
}
```

`RelayMultipartWriter` is **optional**, and shipped only because the framing and
the `Content-Length` have to agree and computing them separately is the usual way
this goes wrong. If your endpoint wants some other body format, build that
instead and write it to the same stream — the relay does not care what the bytes
are.

Its methods throw `RelayMultipartWriter.WriterError`: `.fileNotFound(URL)` or
`.fileNotReadable(URL)` when the file cannot be sized — before anything is sent — and
`.streamWriteFailed` if writing the body to the stream fails part-way.

### File Download (Streaming)

Download large files efficiently using the async streaming download API. Decrypted bytes are written to disk incrementally — the full file is never held in memory.

**Important:**
- `downloadFile(with:to:unencryptedHeaders:pathnamePrefix:timeout:)` is async/throws.
- The library creates and writes the destination file; pre-create the parent directory but you do not need to pre-create the file itself.
- Progress callbacks are available via `RelayStreamCompletionDelegate`.

#### Streaming Download Example

```swift
import Foundation
import Relay

class FileDownloadManager: RelayStreamCompletionDelegate {

    var relay: Relay!

    init(relay: Relay) {
        self.relay = relay
        relay.relayStreamCompletionDelegate = self
    }

    func downloadFile(from endpoint: String, saveTo localURL: URL) async throws {
        var request = URLRequest(url: URL(string: endpoint)!)
        request.httpMethod = "GET"

        _ = try await relay.downloadFile(
            with: request,
            to: localURL,
            pathnamePrefix: nil,
            timeout: 60
        )
        print("Download complete: \(localURL.path)")
    }

    // MARK: - RelayStreamCompletionDelegate

    func streamCompletionPercentage(from relayServerUrl: String,
                                    bytesCompleted: Double,
                                    totalBytes: Double) {
        let percentage = (bytesCompleted / totalBytes) * 100
        DispatchQueue.main.async {
            // Update progress indicator
        }
    }
}

// Usage:
Task {
    do {
        let downloadManager = FileDownloadManager(relay: myRelay)
        let documentsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let saveURL = documentsDir.appendingPathComponent("video.mp4")

        // Ensure the parent directory exists.
        try FileManager.default.createDirectory(
            at: saveURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        try await downloadManager.downloadFile(
            from: "https://your-relay-server.com/api/files/video.mp4",
            saveTo: saveURL
        )
    } catch {
        print("Download failed: \(error)")
    }
}
```

### Server-Sent Events (SSE)

**What you are handed, and what you owe.** The relay decrypts and forwards; it does not
parse `text/event-stream`. `relayServerSentEventDidReceiveData` gives you **raw decrypted
bytes, chunked however the network delivered them** — a call may carry half an event,
several events, or a fragment of a line. That is deliberate: parsing for you would force
you to *remove* the parser you already had, which is the opposite of a drop-in.

You do not have to write one, though. The library ships `RelaySseParser`:

```swift
var parser = RelaySseParser()

// In relayServerSentEventDidReceiveData:
for event in parser.append(data) {
    // event.data: String, event.id / event.event: String?, event.retry: Int?
}

// When the stream ends, flush anything the last chunk left incomplete:
for event in parser.finish() {
    // handle the final events exactly as above
}
```

It is `mutating`, so hold it in a `var`. It is opt-in — ignore it if you already have a
parser you trust.

**Contracts worth knowing before you write the delegate.** These are not obvious and the
first three have bitten people:

- **An origin status is not a failure.** A 404 or 500 from your backend opens
  *successfully* and arrives as the status on `RelayServerSentEventOpenResult.response`.
  Check it yourself; nothing throws.
- **`relayServerSentEventDidReceiveResponse` can fire before `openServerSentEventStream`
  returns.** If you route callbacks by `streamId`, the first one may arrive before you
  have recorded the id the call is about to hand you. Register your delegate state before
  opening, not after.
- **An explicit `cancelServerSentEventStream` produces no `relayServerSentEventDidComplete`.**
  Cancellation is your own action, so it is not reported back to you. If you reset UI
  state only in `didComplete`, a stopped stream leaves your app believing it is still
  streaming. Reset in both paths.
- **Keep a strong reference to your delegate.** `relayServerSentEventDelegate` is `weak`.
  A delegate object created and not retained deallocates immediately and **no events
  arrive, with no error** — there is no error channel on this protocol to tell you.
- **The delegate protocol carries no error parameter.** A mid-stream transport failure
  reaches you as `didComplete`, the same as a clean end. If you need to distinguish them,
  or you want typed errors, use [`request(with:)`](#streaming-a-response-instead-of-buffering-it)
  instead — it throws `RelayClientError` from the `for try await`.

**Which of the two streaming calls to use.** `openServerSentEventStream` is the delegate-based
subscription: use it when you want a long-lived subscription managed for you, identified by
`streamId`, with several running concurrently against one host. `request(with:)` hands the same
decrypted bytes back through an `AsyncThrowingStream` instead, with typed errors, ordering you
control, and cancellation by leaving the loop. If you have no reason to prefer delegates,
`request(with:)` is the simpler contract.


Open a relay-backed SSE stream and receive decrypted events through the `RelayServerSentEventDelegate` protocol. Multiple SSE streams can be active concurrently against the same relay host; each stream is identified by its `streamId: UUID`.

#### SSE Example

```swift
import Relay

class SSEManager: RelayServerSentEventDelegate {

    var relay: Relay!
    private var activeStreamId: UUID?

    init(relay: Relay) {
        self.relay = relay
        relay.relayServerSentEventDelegate = self
    }

    func openStream(endpoint: String) async throws {
        var request = URLRequest(url: URL(string: endpoint)!)
        request.httpMethod = "GET"

        let result = try await relay.openServerSentEventStream(
            with: request,
            pathnamePrefix: nil,
            timeout: 30
        )
        activeStreamId = result.streamId

        // An origin status is not a failure. A 404 or 500 from your backend opens
        // "successfully" and carries that status here -- check it yourself.
        if let http = result.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            activeStreamId = nil
            throw MyError.badStatus(http.statusCode)
        }
    }

    func closeStream() async throws {
        guard let streamId = activeStreamId else { return }
        try await relay.cancelServerSentEventStream(
            relayServerUrlString: "https://your-relay-server.com",
            streamId: streamId
        )
        activeStreamId = nil
    }

    // The library ships the event-stream parser; you do not need to write one.
    // `append` returns whatever complete events the new bytes finished off.
    private var parser = RelaySseParser()

    // MARK: - RelayServerSentEventDelegate

    func relayServerSentEventDidReceiveResponse(from relayServerUrl: String,
                                                streamId: UUID,
                                                response: URLResponse) {
        print("SSE stream \(streamId) opened")
    }

    // `data` is RAW DECRYPTED BYTES, chunked however the network delivered them --
    // not one event per call. A callback may carry half an event, several events, or a
    // fragment of a line. Feed it to a parser rather than printing it.
    func relayServerSentEventDidReceiveData(from relayServerUrl: String,
                                            streamId: UUID,
                                            data: Data) {
        for event in parser.append(data) {
            print("id=\(event.id ?? "-") data=\(event.data)")
        }
    }

    func relayServerSentEventDidComplete(from relayServerUrl: String,
                                         streamId: UUID,
                                         response: URLResponse?) {
        print("SSE stream \(streamId) completed")
        activeStreamId = nil
    }
}
```

### Re-Pairing with the Server

**Deprecated in 5.4.0; you do not need it.** The library repairs itself. A pair the relay can
no longer decode with is replaced (`pairReplaced`); a session the relay has forgotten, after a
relay restart say, is repaired whole (`fullRepairSuccess(475)`); and if a repair cannot reach the
relay (`.fullRepairCatastrophic`, typically because the network dropped), the next request
authenticates and pairs again on its own. In every case the request that hit the problem throws
and is not resent for you, because only you know whether it is safe to send twice. Retry it.

`rePairwithRelayServer` still works and will be removed in a future major version.

### Adjusting Relay Settings

Customize per-host relay behavior using `RelayHostSettings`. Call `adjustRelaySettings` with a `RelayHostSettings` value; if any setting has changed, the library triggers an automatic re-pair.

#### Settings Reference

| Setting | Default | Valid Range | Description |
|---------|---------|-------------|-------------|
| `minPairs` | 5 | > 0 | Free pairs to keep ready: below this, more are paired in the background |
| `basePairs` | 8 | ≥ `minPairs` | Pairs created up front |
| `maxPairs` | 15 | ≥ `basePairs` | Hard upper limit on concurrent pairs |
| `keepAliveInterval` | 300 s | 60 – 600 s | Relay keep-alive ping cadence. Against a v5 relay this is **derived from the server**, not used as written — see below |
| `acquisitionWaitTime` | 1.0 s | ≥ 0 | How long to wait for a free pair when the pool is saturated |

> **`keepAliveInterval` is derived from the relay, not taken from this default.** On
> connecting, the client reads the relay's advertised session timeout and sets the interval
> to a third of it — so a pair is touched twice before it can expire — clamped to 60–600
> seconds. A relay advertising a 7200-second timeout therefore produces a 600-second
> interval, not the 300 above. The default applies only to a relay that advertises no
> timeout. Set the value yourself and your value is kept; the client warns instead if it is
> longer than a third of the relay's timeout.

> **After a long sleep, the pool is replaced rather than tried.** A keep-alive refreshes
> every pair, so while the app runs the relay never expires them. A device that sleeps, or
> an app suspended in the background, for longer than the relay's session timeout comes back
> to pairs the relay has deleted. The client notices on the next request or keep-alive,
> hands the old pairs back, and pairs a fresh set under the same client id, rather than
> letting each pair fail one request first. It also refreshes its token before the relay's
> `tokenMaxAgeSeconds` (a day on Eclypses-hosted relays), so a long-running app keeps its
> client id and pool.

**Note:** `persistPairs` was removed in V5. Pair state is no longer persisted to the keychain.

#### Settings Example

```swift
do {
    try await relay.adjustRelaySettings(
        serverUrl: "https://your-relay-server.com",
        pathnamePrefix: nil,
        settings: RelayHostSettings(
            minPairs: 5,
            basePairs: 8,
            maxPairs: 15,
            keepAliveInterval: 300,
            acquisitionWaitTime: 1.0
        )
    )
    print("Settings updated and re-paired successfully")
} catch {
    print("Failed to adjust settings: \(error.localizedDescription)")
}
```

**Lower-memory / lower-bandwidth configuration:**
```swift
try await relay.adjustRelaySettings(
    serverUrl: "https://your-relay-server.com",
    settings: RelayHostSettings(
        minPairs: 3,
        basePairs: 5,
        maxPairs: 8
    )
)
```

**Read current settings for a host:**
```swift
let currentSettings = try await relay.relaySettings(serverUrl: "https://your-relay-server.com")
```

### Logging

#### Enabling File Logging

```swift
// Enable logging (typically in AppDelegate or app initialization).
// Off by default.
Relay.enableFileLogging(true)
```

#### Reading and Clearing Logs

```swift
do {
    if let logContents = try Relay.readLogFile() {
        print(logContents)
    }
} catch {
    print("Error reading log: \(error.localizedDescription)")
}

Relay.clearLogFile()
```

#### Log Levels

```
INFO    - Normal operations (pairing started, request sent, etc.)
WARNING - Potential issues (retry attempts, unsupported usage)
ERROR   - Failures (pairing failed, decryption error, network timeout)
FAULT   - Critical errors (MTE initialization failure, fatal configuration error)
[TRACE] - Detailed diagnostic steps (pair IDs, state fingerprints); enabled by default
```

#### Configuration warnings

When what the relay reports disagrees with how the client is configured, the library logs
a `WARNING` once per subject per session: a header in `unencryptedHeaders` the relay will
not forward to the origin, a keep-alive interval longer than the server's session timeout,
cookies disabled against a relay that forwards them, a relay reporting no streaming support,
or a pair pool larger than the relay allows. None of them stop a request. They are on by
default because each describes a failure that otherwise surfaces far from its cause. If you
cannot change the server side and want them quiet:

```swift
RelayWarnings.enabled = false
```

**Common log entries:**
```
"Using iOS Relay Version 5.4.1 and MTE Version 4.2.1"  → Relay initialized
"RelayStreamResponse Error: ..."                        → File streaming failed
```

---

## Delegates Reference

The MTE Relay library uses delegates for streaming-specific callbacks. Non-streaming requests and control operations are async/throws and do not require delegates.

### RelayStreamDelegate (Required for file uploads)

```swift
public protocol RelayStreamDelegate: AnyObject {
    func getRequestBodyStream(outputStream: OutputStream)
}
```

Called during `uploadFileStream` to ask your app to write request body bytes into `outputStream`. You must write all bytes and close the stream when done.

---

### RelayStreamResponseDelegate (Optional for streaming operations)

```swift
public protocol RelayStreamResponseDelegate: AnyObject {
    func relayStreamResponse(from relayServerUrl: String,
                             data: Data?,
                             response: URLResponse?,
                             error: Error?)
}
```

Delivers the final response from a streaming upload operation.

---

### RelayStreamCompletionDelegate (Optional, for progress tracking)

```swift
public protocol RelayStreamCompletionDelegate: AnyObject {
    func streamCompletionPercentage(from relayServerUrl: String,
                                    bytesCompleted: Double,
                                    totalBytes: Double)
}
```

Called periodically during upload or download to report progress.

---

### RelayServerSentEventDelegate (Required for SSE)

```swift
public protocol RelayServerSentEventDelegate: AnyObject {
    func relayServerSentEventDidReceiveResponse(from relayServerUrl: String,
                                                streamId: UUID,
                                                response: URLResponse)
    func relayServerSentEventDidReceiveData(from relayServerUrl: String,
                                            streamId: UUID,
                                            data: Data)
    func relayServerSentEventDidComplete(from relayServerUrl: String,
                                          streamId: UUID,
                                          response: URLResponse?)
}
```

All three methods include `streamId` so your app can route interleaved callbacks for concurrent streams. The protocol provides default no-op implementations for all three methods.

---

### Summary: Which Delegates Do I Need?

| Operation | Required Delegates | Optional Delegates |
|-----------|-------------------|--------------------|
| Basic requests (`dataTask`) | None | None |
| File download (`downloadFile`) | None | `RelayStreamCompletionDelegate` |
| Chunked upload (`uploadFileStream`) | `RelayStreamDelegate` | `RelayStreamCompletionDelegate`, `RelayStreamResponseDelegate` |
| SSE (`openServerSentEventStream`) | `RelayServerSentEventDelegate` | None |
| Adjust settings | None | None |

---

## Using your own MTE build

Relay depends on the public MTE build (`mte-client-ios`) and carries that build's licence. If your
organization licenses its own MTE build from Eclypses, Relay runs on it without code changes. Make
two changes to the app: swap the package, and give Relay your build's licence.

### 1. Swap the package

Your MTE build must be a Swift package laid out like the public one: the package's **folder is
named `mte-client-ios`**, and its product and module are both `Mte`. Add it to the app as a local
package and link its `Mte` product to the app target. In Xcode, use **File > Add Package
Dependencies... > Add Local...**. In XcodeGen:

```yaml
packages:
  Relay:
    url: https://github.com/Eclypses/mte-relay-client-ios.git
    from: 5.4.1
  Mte:
    path: ../vendor/mte-client-ios      # your build
targets:
  App:
    dependencies:
      - package: Relay
        product: Relay
      - package: Mte
        product: Mte
```

Swift Package Manager then uses your package wherever Relay asks for `mte-client-ios`. That
includes SocketX, if the app uses it. Check the build log: under "Resolved source packages",
`Mte:` shows your local path, and no `mte-client-ios` URL is listed.

The folder name is how Swift Package Manager matches the two packages. Under any other name the
build fails with `unable to override package 'Mte' because its identity 'mte-client-ios' doesn't
match override's identity (directory name)`.

### 2. Give Relay the licence

Add your build's licence to the app's `Info.plist`:

```xml
<key>MteLicenseCompany</key>
<string>Your Company, Inc.</string>
<key>MteLicenseKey</key>
<string>(the key that came with your MTE build)</string>
```

When the first `Relay` is created, Relay settles the licence once for the whole app:

1. If MTE already works, because the app or SocketX licensed it, Relay leaves it alone.
2. Otherwise it uses the licence in `Info.plist`.
3. Otherwise it uses the public licence built into Relay.

Set both keys or neither. With only one, `Relay()` fails instead of falling back. SocketX reads the
same two keys, so one entry covers both libraries. On success Relay logs `MTE 4.2.1 licensed to
"Your Company, Inc." from Info.plist`; a refusal logs `License Check failed`, and the next line
says why. It never logs the key.

**Licensing in code instead.** If the app calls `MteBase.initLicense(company, key)` itself, it must
do so **before it creates the first `Relay`**. MTE's licence is shared by the whole app, and an MTE
build refuses any licence but its own. Without an `Info.plist` licence, a `Relay` created first
tries the public licence. Your build refuses it, and that `Relay` fails for the rest of the run. A
refused licence also leaves MTE unlicensed until someone calls `initLicense` again with the right
one. The `Info.plist` keys avoid this ordering rule.

**If the licence is refused**, `Relay()` throws `RelayClientError.licenseCheckFailed`. Its message
names the company and where the licence came from, never the key, for example: `MTE license check
failed: this MTE build refused the license for "Your Company, Inc." from Info.plist
(MteLicenseCompany, MteLicenseKey). Check both values against the license that came with your MTE
build.` If the message names the public licence instead, the app is linked against your build but
gives Relay no licence for it: add the `Info.plist` keys.

The licence is fixed when the app is built, so a wrong one fails on every launch, starting with
the first run in development. If your build pipeline sets the keys per configuration, run the
Release build once before you ship it.

The relay must use the same MTE settings as your build. If they differ, pairing fails with `490
profile_mismatch`. Your Eclypses contact configures the relay to match.

---

## Troubleshooting

### Pairing Issues

**Problem: Pairing fails repeatedly**

Solutions:
1. Check relay server is running and reachable
2. Verify server URL has no trailing slash and uses the correct protocol (https)
3. Check network connectivity (firewall, VPN)
4. Once the relay is reachable, send the request again; the library pairs again by itself

---

**Problem: A request fails with `pairReplaced` or `fullRepairSuccess` after a relay restart**

That is recovery working. The relay names what went wrong in `X-MTE-Relay-Error`, and the library acts on it before throwing: a pair the relay can no longer decode with (`470`–`474`, `477 eof_before_end`, `486`) is replaced and the request throws `pairReplaced(code)`; a session the relay has forgotten (`475 invalid_client_id`) is repaired whole and throws `fullRepairSuccess(475)`. The request was not delivered, and is not retried for you, because only you know whether it is safe to send twice. Retry it. `pairReplaceFailed` and `fullRepairCatastrophic` mean recovery itself failed, usually because the relay was unreachable: check it is reachable, then retry; the next request pairs again by itself.

---

**Problem: `pairCapacityExhausted` error**

All `maxPairs` pairs are checked out and none became available within `acquisitionWaitTime`. Increase `maxPairs` or `acquisitionWaitTime` in `RelayHostSettings`, or reduce concurrency on the app side.

This is a *local* limit — your own pool is busy. It is not the relay refusing, which is the
next entry and reads similarly.

---

**Problem: `pairingFailed` whose message contains `490 pair_limit`**

The relay is refusing because this client already holds as many pairs as it allows
(`maxPairsPerClient`, typically 200). That is the relay's count, not your pool's.

The client keeps its client id across launches — that identity is how a multi-replica relay
routes you back to your own pair state — so pairs accumulate under one id rather than being
orphaned under a new one each run. To keep that from growing without bound the client records
every pair it finishes with and asks the relay to delete them on the next keep-alive, and on a
490 `pair_limit` it flushes that list and retries once before giving up.

If you still see this:

1. It resolves on its own. The relay reclaims idle pairs, so a client that stops and waits
   recovers without intervention.
2. Check for a pool far larger than the app needs — `basePairs` multiplied by many short-lived
   `Relay` instances is the usual cause. **Create one `Relay` and keep it**, rather than one
   per screen or per request.
3. A build older than this one never returned pairs at all, so an id used heavily by an
   earlier version may carry a backlog that only ages out.

---

**Problem: `incompatibleRelay`**

The relay speaks a protocol, or uses cryptographic parameters, this client cannot work with.
The message names both sides, so read it before changing anything — it says what has to
change and which end has to change it. Common causes:

- **The relay does not offer frame version 2.** It predates this client; the relay has to be
  upgraded.
- **Kyber strength differs.** The relay's `kyberStrength` and this client's build disagree.
  Neither side can adapt; the deployment has to match.
- **The MTE profile settings differ.** Note that the *probe* differing is normal and is only a
  warning: a mobile client links the MTE **client** build and the relay links the **server**
  build, so their probes differ by design, precisely when the deployment is correct. Only the
  settings decide interoperability.

---

**Problem: the relay answers 478 to a plain request for its discovery document**

`GET /api/mte-relay` without a `frameVersions` query parameter is how a pre-version-2 SDK
identifies itself, and the relay answers **478** with an error frame rather than JSON. This
client always sends the parameter; you only meet this reading discovery yourself, with `curl`
or a health check:

```
GET https://your-relay-server.com/api/mte-relay?frameVersions=2
```

---

### Network & Connection Issues

**Problem: Requests fail with timeout errors**

Solutions:
1. The default configuration lets a relayed request go 300 seconds without data
   (`URLSessionRelayHTTPClient.relayIdleTimeout`), longer than any idle limit a relay
   advertises, so a quiet event stream lasts as long as the relay keeps it open. A
   `URLSessionConfiguration` you pass keeps its own `timeoutIntervalForRequest`, which is 60
   seconds unless you change it
2. Chunk size is not tunable and does not need to be. The relay advertises
   `maxFrameBytes` and the client sizes every DATA frame to it — a larger chunk would be
   refused 481 `frame_too_large` and a smaller one would only cost more operations

---

**Problem: "Unable to retrieve Relay Server URL from request"**

Ensure your URLRequest has a valid, properly formatted URL with no spaces.

---

### Streaming Issues

**Problem: File uploads fail or freeze**

Solutions:
1. Verify the file exists and is readable
2. Ensure `relay.relayStreamDelegate` is set
3. Ensure `getRequestBodyStream` closes the output stream when done
4. Verify `Content-Length` header is set and matches the exact total multipart byte count

---

**Problem: A download fails with a 500 from the relay**

Solutions:
1. Ensure the destination directory exists before calling `downloadFile`
2. Check the `unencryptedHeaders` list you passed. Three cases, which behave differently:
   ```swift
   // Throws invalidConfiguration: Content-Type is reserved and always encrypted.
   unencryptedHeaders: ["Content-Type"]

   // Harmless: naming a header the request does not set. Only headers actually
   // present are considered, so this is a no-op rather than an error.
   unencryptedHeaders: ["X-Not-Set"]

   // Ordinary use: expose only what a hop between you and the relay must read.
   unencryptedHeaders: ["traceparent"]
   ```

---

**Problem: Downloads produce corrupted files**

1. Ensure the destination directory exists:
   ```swift
   try FileManager.default.createDirectory(
       at: localURL.deletingLastPathComponent(),
       withIntermediateDirectories: true
   )
   ```
2. Check disk space
3. Verify response status code is 200–299

---

### Memory & Performance Issues

**Problem: High memory usage during file operations**

1. Use streaming APIs for all large files — never `dataTask` for multi-MB transfers.
   A streamed upload holds one buffer, not the file
2. Reduce `maxPairs` if many transfers run at once — each concurrent transfer holds a
   pair and a buffer of its own

---

**Problem: Slow performance**

1. Increase `maxPairs` for more concurrent request capacity
2. Check network conditions

---

### Debugging Tips

1. **Enable file logging:**
   ```swift
   Relay.enableFileLogging(true)
   ```

2. **Use network debugging tools** — Charles Proxy or Proxyman to inspect traffic

3. **Test with a simple request first:**
   ```swift
   var request = URLRequest(url: URL(string: "https://your-relay-server.com/ping")!)
   let (data, response) = try await relay.dataTask(with: request)
   print("Ping: \(response), bytes=\(data.count)")
   ```

4. **Check MTE version:** `MteBase` comes from the `Mte` module, which arrives as
   a transitive dependency — you must import it explicitly to use it directly.
   ```swift
   import Mte
   print("MTE Version: \(MteBase.getVersion())")
   ```
   Relay also logs both versions at startup, so you can read them from the log
   without importing anything.

---

## API Reference

### `RelayClientError` — Typed Error Surface

All async `Relay` methods throw `RelayClientError`. Catch it to handle specific failure modes:

```swift
do {
    let (data, response) = try await relay.dataTask(with: request)
} catch RelayClientError.pairReplaced(_), RelayClientError.fullRepairSuccess(_) {
    // Recovered, but this request was not delivered. Retry it if it is safe to send twice.
} catch RelayClientError.pairReplaceFailed(_), RelayClientError.fullRepairCatastrophic(_) {
    // Recovery could not reach the relay. The next request pairs again by itself once it can.
} catch RelayClientError.pairingFailed(let reason) {
    print("Pairing failed: \(reason)")
} catch RelayClientError.pairCapacityExhausted(let max) {
    print("All \(max) pairs are saturated — reduce concurrency or raise maxPairs")
} catch RelayClientError.operationTimedOut(let seconds) {
    print("Request timed out after \(seconds)s")
} catch {
    print("Unexpected error: \(error)")
}
```

| Case | Meaning |
|------|---------|
| `licenseCheckFailed` | Only with your own MTE build; see [Using your own MTE build](#using-your-own-mte-build) |
| `invalidServerURL` | Server URL could not be parsed |
| `invalidRequestURL` | Request URL is missing or malformed |
| `invalidURLComponents` | Request URL components could not be constructed |
| `hostResolutionFailed` | Could not resolve or create a relay host for the request |
| `requestPreparationFailed` | Frame or request could not be encoded (e.g. missing Content-Length) |
| `pairCapacityExhausted(Int)` | All pairs are in-use and none freed within `acquisitionWaitTime`; value is `maxPairs` |
| `encodingFailed` | MTE encode step failed |
| `decodingFailed` | Not produced by 5.3.x; kept so existing `switch` statements compile. A decode failure on the relay arrives as `pairReplaced(473)` or `pairReplaceFailed(473)` |
| `networkFailure` | Underlying URLSession error |
| `invalidRelayResponse` | Relay response was missing required metadata |
| `fileWriteFailed(String)` | Downloaded file could not be written to the given path |
| `operationCancelled` | Operation was explicitly cancelled |
| `operationTimedOut(TimeInterval)` | Operation exceeded the provided timeout |
| `pairingFailed(String)` | Pairing handshake failed with given reason |
| `statePersistenceFailed(String)` | MTE state could not be persisted |
| `pairReplaced(Int)` | Per-pair repair succeeded after the given relay status code; caller may retry |
| `pairReplaceFailed(Int)` | Per-pair repair failed after the given relay status code |
| `fullRepairSuccess(Int)` | Full repair succeeded after the given relay status code; caller may retry |
| `fullRepairCatastrophic(Int)` | Full repair failed after the given relay status code |
| `relayStatus(Int, String?)` | Relay returned an unhandled status code |
| `invalidConfiguration(String)` | An `unencryptedHeaders` list that cannot be honoured — an empty name, `"*"` alongside other entries, a name that is not an RFC 7230 token, or a reserved name that is always encrypted. Thrown before pairing, so a malformed list fails immediately rather than on the first request |
| `incompatibleRelay(String)` | The relay speaks a protocol, or uses cryptographic parameters, this SDK cannot work with. The message names both sides, so it says what has to change |
| `requestTooLarge(sizeBytes:limitBytes:measuring:)` | The request is larger than the relay will accept. **Nothing was sent.** `sizeBytes` is your body (or a streamed upload's declared `Content-Length`), the number the relay counts. See [Size limits](#size-limits) |
| `invalidHeaderName(String)` | A header name that is not an RFC 7230 token. Caught here because header names travel inside the encrypted metadata: left to the relay it surfaces as a 502 with nothing to say which header caused it |
| `relayRejectedRequest(statusCode:)` | The relay answered, but not with a frame — a plain 400, 502 or similar. Not an MTE failure and not grounds to touch the pair |
| `logReadFailed` | Log file could not be read |
| `underlying(String)` | Wraps an unrecognized underlying error |
| `clientCertificateRefused(reason:message:)` | The server refused this client's certificate or wanted one. `reason`: `client_cert_required`, `client_cert_forbidden`, `authz_revoked` (HTTP 484) or `handshake_refused`. See [Client certificates](#client-certificates-mutual-tls) |
| `clientIdentityUnavailable(String)` | The client identity is set but could not be read; nothing was sent |
| `serverCertificateUntrusted(String)` | The server's certificate failed the trust check |

---

### Relay Class Methods

#### `init(httpClient: RelayHTTPClient = URLSessionRelayHTTPClient()) async throws`
Initializes the Relay instance.
- Throws `RelayClientError.licenseCheckFailed` only with your own MTE build; see [Using your own MTE build](#using-your-own-mte-build).
- `httpClient` is injectable for testing or custom transport (e.g. certificate pinning).
- **Usage:** `let relay = try await Relay()`

---

#### `dataTask(with:unencryptedHeaders:pathnamePrefix:) async throws -> (Data, URLResponse)`
Makes an encrypted HTTP request. Every parameter except `with` has a default, so
`relay.dataTask(with: request)` is a complete call — which is why the examples
above pass only the request.

```swift
func dataTask(with request: URLRequest,
              unencryptedHeaders: [String]? = nil,
              pathnamePrefix: String? = nil) async throws -> (Data, URLResponse)
```

- **Parameters:**
  - `with`: URLRequest to send (URL scheme+host+port is used to locate the relay host)
  - `unencryptedHeaders`: Header names to leave unencrypted, matched case-insensitively. Everything else is encrypted; `nil` or `[]` encrypts everything
  - `pathnamePrefix`: Optional path prefix for relay routing
- **Returns:** `(Data, URLResponse)`
- **Throws:** `RelayClientError`

---

#### `request(with:unencryptedHeaders:pathnamePrefix:) -> AsyncThrowingStream<RelayResponseEvent, Error>`
The streaming form of `dataTask`. Use it when you want the status and headers before the
body has finished arriving, or when the body does not finish — a long-lived
`text/event-stream`, a large download you are processing as it lands. `dataTask` is this
call with the chunks collected for you, so anything `dataTask` can send, this can send.

```swift
func request(with request: URLRequest,
             unencryptedHeaders: [String]? = nil,
             pathnamePrefix: String? = nil) -> AsyncThrowingStream<RelayResponseEvent, Error>
```

`RelayResponseEvent` is the only type you need alongside it:

```swift
public enum RelayResponseEvent {
    case response(HTTPURLResponse)   // once, when status and headers are known
    case chunk(Data)                 // decrypted body bytes, in arrival order
}
```

Note `HTTPURLResponse`, not the `URLResponse` the buffered calls return — there is no
cast to write.

**The contract.** A stream yields `.response` exactly once, then zero or more `.chunk`
values, then finishes. Finishing is normal completion. A failure throws from the
`for try await`, and what it throws is `RelayClientError`, the same as every buffered
call — the stream is not `async throws` itself, but its errors are.

An origin status is not a failure: a 404 or a 500 from your backend arrives as a normal
`.response` carrying that status, exactly as it would from `dataTask`. Only a relay or
transport failure throws.

**Leaving the loop early is safe and is how you cancel.** Breaking or returning out of
the `for try await` tears the stream down and cancels the work behind it — the in-flight
request is abandoned and its pair returns to the pool. There is no separate cancel call
to make, and `cancelStreamingOperations` is about file transfers, not this. A stream
cancelled this way finishes *without* throwing, which is the one case where it can end
without having yielded a `.response`.

Accumulating the body yourself is the one piece of real work this API asks for, and it
is the difference from `dataTask`:

```swift
var status: Int?
var body = Data()

for try await event in try await relayInstance().request(with: request) {
    switch event {
    case .response(let http):
        status = http.statusCode
        // Returning here cancels the request; nothing further arrives.
        guard (200...299).contains(http.statusCode) else { return }
    case .chunk(let data):
        // Decrypted bytes, in arrival order. The relay does not parse them --
        // text/event-stream framing is yours to handle, the same as before MTE.
        body.append(data)
    }
}
// The loop ending is success. `body` now holds what `dataTask` would have returned.
```

- **Parameters:** as `dataTask`
- **Returns:** `AsyncThrowingStream<RelayResponseEvent, Error>`
- **Note:** not `async throws` itself — the stream is returned immediately and the work
  happens as you iterate it

---

#### `uploadFileStream(request:unencryptedHeaders:pathnamePrefix:) async throws -> (Data, URLResponse)`
Uploads a file using chunked MKE streaming. Bytes are never loaded entirely into memory.
- **Requires:** `relayStreamDelegate` must be set; `Content-Length` header must be a positive integer matching the total unencrypted body size
- **`unencryptedHeaders`:** honoured on this path exactly as on `dataTask`. Naming a header exposes its value on the hop to the relay
- **Progress:** Reported via `relayStreamCompletionDelegate`
- **Returns:** `(Data, URLResponse)` — decoded server response

---

#### `downloadFile(with:to:unencryptedHeaders:pathnamePrefix:timeout:) async throws -> URLResponse`
Downloads and decrypts a file, writing it to `destinationURL` incrementally.
- **Parameters:**
  - `with`: URLRequest configured for download
  - `to`: Local destination `URL`
  - `unencryptedHeaders`: Header names to leave unencrypted (optional; default encrypts everything)
  - `pathnamePrefix`: The path the relay is mounted under (optional; see [Relay mounted under a path](#relay-mounted-under-a-path))
  - `timeout`: Optional timeout in seconds. When it expires the download is stopped, its partial file truncated, and `operationTimedOut` thrown. A non-positive value throws `invalidConfiguration`
- **Cancellation:** cancelling the task that awaits this stops the download and throws `operationCancelled`; the same holds for `uploadFileStream`
- **Returns:** `URLResponse`
- **Throws:** `RelayClientError`

---

#### `openServerSentEventStream(with:unencryptedHeaders:pathnamePrefix:timeout:) async throws -> RelayServerSentEventOpenResult`
Opens a relay-backed SSE stream.
- **Requires:** `relayServerSentEventDelegate` must be set to receive callbacks
- **Returns:** `RelayServerSentEventOpenResult` — contains `streamId: UUID` and `response: URLResponse`
- Multiple SSE streams may be active concurrently against the same relay host

---

#### `cancelServerSentEventStream(relayServerUrlString:streamId:pathnamePrefix:) async throws`
Cancels one active SSE stream for the given relay origin.
- No-ops if the host is not instantiated or the `streamId` is unknown

---

#### `rePairwithRelayServer(relayServerUrlString:pathnamePrefix:) async throws`
**Deprecated in 5.4.0.** Forces a full MTE re-pairing with the relay server. Not needed: the library repairs itself, including after a repair that could not reach the relay. It still works and will be removed in a future major version.

---

#### `cancelStreamingOperations(relayServerUrlString:pathnamePrefix:) async throws`
Cancels all in-progress streaming upload and download operations for the given relay origin. No-ops if no operations are in progress. To cancel one transfer, cancel the task that is awaiting it.

---

#### `relaySettings(serverUrl:pathnamePrefix:) async throws -> RelayHostSettings`
Returns the current per-host settings for the given relay origin.

---

#### `adjustRelaySettings(serverUrl:settings:) async throws`
#### `adjustRelaySettings(serverUrl:pathnamePrefix:settings:) async throws`
Updates host-scoped relay configuration. If any setting has changed, the host is rebuilt and pairs one pool under the new settings.
- **Parameters:**
  - `serverUrl`: URL of your relay server
  - `pathnamePrefix`: The path the relay is mounted under (optional)
  - `settings`: `RelayHostSettings` with the desired configuration
- **Validation:** `keepAliveInterval` 60–600 s; pool ordering `minPairs ≤ basePairs ≤ maxPairs`

---

#### `setClientIdentity(_:) async throws`
Sets, replaces or removes (`nil`) the client certificate. The next connection presents it, and each
relay host pairs again before its next request. Passing the identity in force does nothing. Throws
`invalidConfiguration` unless the relay was built with `URLSessionRelayHTTPClient(configuration:tls:)`.
- **Usage:** `try await relay.setClientIdentity(try RelayClientIdentity.pkcs12(data, password: password))`

---

#### Static Methods

##### `enableFileLogging(_ enabled: Bool)`
Enables or disables file logging (default: off).

##### `readLogFile() throws -> String?`
Returns the log file contents, or `nil` if no log file exists.
- **Throws:** `RelayClientError.logReadFailed`

##### `clearLogFile()`
Deletes the log file.

---

### Delegate Properties

```swift
var relayStreamDelegate: RelayStreamDelegate?                        // strong — required for upload
weak var relayStreamCompletionDelegate: RelayStreamCompletionDelegate?
weak var relayStreamResponseDelegate: RelayStreamResponseDelegate?
weak var relayServerSentEventDelegate: RelayServerSentEventDelegate?
```

`relayStreamDelegate` is a **strong** reference to keep the delegate alive during streaming. The others are `weak`.

---

### Key Classes and Protocols

- **`Relay`** — Main entry point for all secure network operations
- **`RelayClientError`** — Typed `Error` enum thrown by all async `Relay` methods
- **`RelayHostSettings`** — Per-host configuration struct passed to `adjustRelaySettings`
- **`RelayHTTPClient`** — Injectable async transport protocol; default is `URLSessionRelayHTTPClient`
- **`RelayTLSOptions`**: Client identity and trusted certificates for `URLSessionRelayHTTPClient(configuration:tls:)`
- **`RelayClientIdentity`**: A client certificate and key: `pkcs12(_:password:)`, `keychain(label:accessGroup:)` or `identity(_:certificates:)`
- **`RelaySseParser`** — Opt-in `text/event-stream` parser. `append(_:) -> [Event]` as bytes arrive, `finish() -> [Event]` at the end; `Event` carries `data`, `id`, `event`, `retry`
- **`RelayResponseEvent`** — What `request(with:)` yields: `.response(HTTPURLResponse)` once, then `.chunk(Data)` as decrypted body bytes arrive
- **`RelayStreamDelegate`** — Protocol for providing body bytes during chunked upload
- **`RelayStreamResponseDelegate`** — Protocol for receiving streaming operation results
- **`RelayStreamCompletionDelegate`** — Protocol for receiving progress updates
- **`RelayServerSentEventDelegate`** — Protocol for relay-backed SSE lifecycle callbacks
- **`RelayServerSentEventOpenResult`** — SSE open result: `streamId` and `response`

---

## Migration from V4

If you are upgrading from V4 (any 4.x release), the following breaking changes require code updates.

### Minimum platform requirements

| | V4 | V5 |
|--|--|--|
| Minimum iOS | 14.0 | **16.0** |
| Minimum Swift | 5.5 | **5.7** |

### `dataTask` — callback → async/throws

```swift
// V4 — callback closure
await relay.dataTask(with: request, headersToEncrypt: headers, pathnamePrefix: prefix) { data, response, error in
    // handle result
}

// V5 — async/throws
let (data, response) = try await relay.dataTask(with: request,
                                                pathnamePrefix: prefix)
```

> **`headersToEncrypt` is now `unencryptedHeaders`, and the meaning is inverted.**
> V4 encrypted only what you listed. V5 encrypts everything and exposes only what
> you list. Porting a V4 list unchanged would send exactly the headers you meant
> to protect in the clear — in most cases the correct migration is to drop the
> argument entirely.

Remove any conformance to `RelayResponseDelegate` — the `relayResponse(success:responseStr:errorMessage:)` protocol is gone.

### `downloadFile` — renamed and now async

```swift
// V4 — synchronous throws
try relay.downloadFileStream(request: request,
                             downloadUrl: destinationURL,
                             headersToEncrypt: headers,
                             pathnamePrefix: prefix)

// V5 — async/throws; parameter labels changed
let response = try await relay.downloadFile(with: request,
                                            to: destinationURL,
                                            pathnamePrefix: prefix,
                                            timeout: 60)
```

### `uploadFileStream` — now async/throws

```swift
// V4 — synchronous throws (result delivered via RelayStreamResponseDelegate only)
try relay.uploadFileStream(request: request,
                           headersToEncrypt: headers,
                           pathnamePrefix: prefix)

// V5 — async/throws; result returned directly
let (data, response) = try await relay.uploadFileStream(request: request,
                                                        pathnamePrefix: prefix)
```

### `adjustRelaySettings` — individual params → `RelayHostSettings` struct

```swift
// V4 — individual parameters (removed in V5)
try await relay.adjustRelaySettings(serverUrl: url,
                                    pathnamePrefix: prefix,
                                    newStreamChunkSize: 1_048_576,
                                    newPairPoolSize: 5,
                                    persistPairs: false)

// V5 — RelayHostSettings struct
try await relay.adjustRelaySettings(
    serverUrl: url,
    pathnamePrefix: prefix,
    settings: RelayHostSettings(
        minPairs: 5,
        basePairs: 8,
        maxPairs: 15,
        keepAliveInterval: 300,
        acquisitionWaitTime: 1.0
    )
)
```

Note: `persistPairs` has been **removed** — pair state is no longer persisted to the keychain.

### `rePairwithRelayServer` — argument label added

```swift
// V4 — positional first argument
try await relay.rePairwithRelayServer("https://your-relay-server.com", pathnamePrefix: prefix)

// V5 — named argument required
try await relay.rePairwithRelayServer(relayServerUrlString: "https://your-relay-server.com",
                                      pathnamePrefix: prefix)
```

### New error cases

V5 adds several new `RelayClientError` cases used by the dynamic pair pool and repair paths. Update any exhaustive `switch` statements over `RelayClientError` to handle: `pairCapacityExhausted(Int)`, `pairReplaced(Int)`, `pairReplaceFailed(Int)`, `fullRepairSuccess(Int)`, `fullRepairCatastrophic(Int)`, `relayStatus(Int, String?)`.

---

## Support
**Email:** [customer_support@eclypses.com](mailto:customer_support@eclypses.com)  
**Web:** [www.eclypses.com](https://www.eclypses.com)  
**Developer Portal:** [developers.eclypses.com/dashboard](https://developers.eclypses.com/dashboard)

---

## Source Layout (for contributors)

The `Classes/Relay/` directory keeps the public interface clearly separated from implementation:

```
Classes/Relay/
├── API/                        # Primary public entry points
│   ├── Relay.swift             # Main entry point (Relay class)
│   ├── RelayClientError.swift  # Typed error surface
│   └── RelaySseParser.swift    # Opt-in text/event-stream line parser
├── Internal/                   # Implementation detail — not part of the public API
│   ├── Models/                 # Internal data models (APIResult, StoredPair, etc.)
│   ├── Enums.swift
│   ├── Extensions.swift
│   ├── GeneralHelpers.swift
│   ├── HeaderHelper.swift
│   ├── HostStorageHelper.swift
│   ├── KeychainHelper.swift
│   ├── LogHelper.swift
│   ├── MteHelper.swift
│   ├── PairingHelper.swift
│   ├── PairPool.swift
│   └── RelayHeaderCodec.swift
├── Pairing/
│   └── Pair.swift              # MTE encoder/decoder pair lifecycle
├── Storage/
│   ├── RelayHostSettings.swift # Public per-host settings struct
│   └── Settings.swift          # Internal global configuration
├── Streaming/
│   ├── FileStreamDownload.swift
│   ├── FileStreamUpload.swift
│   ├── RelayServerSentEventOpenResult.swift   # Public SSE open result
│   ├── RelayServerSentEventStream.swift
│   └── Delegates/              # Public and internal stream callback protocols
└── Transport/
    ├── Host.swift
    ├── HostPairingCoordinator.swift
    ├── HostRepairCoordinator.swift
    ├── HostSession.swift
    ├── HostSessionRegistry.swift
    ├── RelayHTTPClient.swift   # Public protocol + default implementation
    ├── RelayRequestBuilder.swift
    ├── RelayResponseDecoder.swift
    ├── ReservedPairFinalizer.swift
    ├── ServerSentEventPairFinalizer.swift
    └── StreamingRelayStatusHandler.swift
```

**Rule of thumb:** `Relay.swift`, `RelayClientError.swift`, `RelayHostSettings.swift`, the public delegate/result types under `Streaming/`, and `RelayHTTPClient.swift` are the supported public API surface.

---
**All trademarks of Eclypses Inc.** may not be used without Eclypses Inc.'s prior written consent.
