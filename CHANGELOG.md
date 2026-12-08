# Changelog

All notable changes to this project will be documented in this file.

## [5.4.1] - 2026-12-08

### Fixed
- **A refused client certificate reported as an untrusted server.** A server that refuses the
  client's certificate after it was accepted earlier, for example because it was revoked, ends
  the handshake with TLS alert 42. URLSession reports that with the server trust code (`-1202`),
  and the call failed with `serverCertificateUntrusted`, which blamed the server's certificate.
  It now fails with `clientCertificateRefused` `handshake_refused`, as an expired certificate
  already did. The client now checks the server's certificate under system trust too, only to
  learn that it passed; the decision and the error for a certificate that fails are unchanged.
  Found by lab row R4; row R4s covers system trust.


## [5.4.0] - 2026-11-30

### Added
- **Use your own MTE build.** An app linked against its own MTE build can give Relay that build's
  licence in `Info.plist` (`MteLicenseCompany`, `MteLicenseKey`). SocketX reads the same keys. See
  "Using your own MTE build" in the README, which also covers swapping the `mte-client-ios`
  package.
- **Client certificates (mutual TLS).** `URLSessionRelayHTTPClient(configuration:tls:)` takes
  `RelayTLSOptions`: a `RelayClientIdentity` (`pkcs12(_:password:)`, `keychain(label:accessGroup:)`
  or `identity(_:certificates:)`) and optional `trustedCertificates`, the only anchors for relay
  hosts when set. The identity is presented on discovery, pairing, keep-alive, requests, event
  streams, uploads and downloads, only when the server asks for one.
- `Relay.setClientIdentity(_:)` sets, replaces or removes the identity. The next connection presents
  it, and each relay host pairs again before its next request, so the relay never answers 475 for
  the change. On iOS a resumed TLS session keeps the identity it was made with, so a new identity
  takes effect at the next full handshake.
- `RelayClientError.clientCertificateRefused(reason:message:)`, `clientIdentityUnavailable(_:)`
  and `serverCertificateUntrusted(_:)`. `reason` is `client_cert_required`,
  `client_cert_forbidden` or `authz_revoked` (HTTP 484), or `handshake_refused` when the server
  ends the TLS handshake within 10 seconds of asking for a certificate, with no response. A
  network drop at that moment reads the same.
- After a refusal or an untrusted server the relay sends nothing to that server on its own (no
  keep-alive, no background or replacement pairing) until a call gets an answer from it or
  `setClientIdentity` runs.
- The 484 reasons `client_cert_required` and `client_cert_forbidden` in the error registry, from
  the spec vectors of unified-mte-relay c7eb443.

### Changed
- **Source breaking.** An exhaustive `switch` over `RelayClientError` needs the three new cases,
  and a 484 with one of the three certificate reasons now throws `clientCertificateRefused`
  instead of `relayStatus(484, _)` or a `pairingFailed` string.
- The keep-alive, discovery and pairing calls pass the client certificate and trust failures
  through unchanged instead of folding them into `pairingFailed`.
- Relay no longer licenses MTE if MTE already works, so a licence set by the app or by SocketX is
  left alone. Before, Relay always applied its built-in licence. On an MTE build that refuses it,
  that call also un-licensed MTE for the rest of the app.
- `RelayClientError.licenseCheckFailed` now says which licence was refused and where it came from
  (company only, never the key).

### Deprecated
- `rePairwithRelayServer` (both overloads). The library already repairs itself, and with the
  fix below that includes a repair that could not reach the relay. It still works and will be
  removed in a future major version. `adjustRelaySettings` still re-pairs when a setting changes.

### Fixed
- After a full repair that could not reach the relay (`.fullRepairCatastrophic`), every later
  request failed with "No relay session ... authenticate first" until the app called
  `rePairwithRelayServer` or restarted. The next request now authenticates and pairs again by
  itself, as the Android and browser clients do.


## [5.3.1] - 2026-11-09

### Added
- `RelayServerSentEventDelegate.relayServerSentEventDidFail(from:streamId:error:)`, with a default
  empty implementation, so existing conformers compile unchanged.

### Changed
- `Package.swift` no longer declares macOS. The MTE binary ships only iOS device and simulator
  slices, so the package never built for macOS; it is now iOS 16+ only, as `mte-client-ios` is.
- Removed comments pointing at an internal logging guide that is not shipped.

### Fixed
- **Relay errors run their recovery again.** Recovery was keyed on the 559-569 statuses of the
  previous protocol, which a frame version 2 relay never sends, so none ran. It is now keyed on the
  `X-MTE-Relay-Error` reason, as on Android. A relay that no longer accepts the session (475
  `invalid_client_id` or `invalid_token`) triggers a full repair, and the request fails with
  `fullRepairSuccess(475)`; before, the client stayed broken until relaunched. A refused
  replacement pair escalates the same way. 470-474 fail with `pairReplaced`, and back-off reasons
  back off without discarding the pair.
- A relay refusal fails with `relayStatus(code, reason)`, e.g. `relayStatus(481, "body_too_large")`,
  so the relay's own limit can be told apart from a proxy's 413 (`relayRejectedRequest`), which
  now leaves the pair in use.
- An origin answering a 559-569 status no longer has its pair replaced; the origin's status is
  the caller's to read.
- A delegate-path event stream that failed after opening was reported as completed, handing the
  caller a truncated body; it now calls `relayServerSentEventDidFail`.
- **A relay host that does not resolve fails the request.** The default configuration set
  `waitsForConnectivity`, so a mistyped host waited out the seven-day resource timeout with no
  error; Android fails in milliseconds. `relayDefault()` now leaves it false, as `URLSession.shared`
  does. Pass your own configuration to wait for the network.
- **A body exactly at the relay's cap is sent.** The pre-send check compared the encrypted frame
  with `maxRequestBodyBytes`, but the relay counts the decoded plaintext, so bodies from the cap
  down to about 0.4% under it were refused locally although the relay accepts them. The check
  now compares the body; `measuringFrame` is no longer produced.
- The quick-start said the key exchange is Kyber-512. It is Kyber-1024.
- The README said to catch `decodingFailed` and re-pair after a relay restart, and that the library
  detects `mte_status_token_does_not_exist`. Neither is true of frame version 2: `decodingFailed`
  is not produced, and a restart surfaces as `fullRepairSuccess(475)` with the session already
  repaired. The troubleshooting entry, the re-pair guidance and the error sample now say so.
- The live conformance test for the cap expected a body exactly at it to be refused, the 5.3.0
  behaviour. It now sends one at the cap and expects 200, and one byte over and expects
  `requestTooLarge` measuring the body, with nothing sent.
- **A response that stops without END is a failure, not a complete body.** Every ordinary request
  and every event stream reported success when the connection closed, whether or not the relay's
  END frame had arrived, so a body cut short by a dropped connection or something between the app
  and the relay reached the caller as the whole of it. Sections 4 and 9 bind END into the
  ciphertext precisely so this is caught; downloads and uploads already checked, and Android
  always has.
- **A pair is no longer lost each time it is returned to a full pool.** Returning a pair to a pool
  that had grown to `maxPairs` discarded it, because the count included the pair coming back, and
  the discard was never named in a drop list, so the relay kept it alive against
  `maxPairsPerClient`. A pool at its cap now keeps its pairs; one over its cap discards and hands
  the pair back.
- **A failed on-demand pairing no longer leaves a dead pair in the pool.** The new pair counted
  from the moment it was minted, so each pairing that failed (offline, relay down) held a place up
  to `maxPairs` until the pool reported itself exhausted with no usable pair in it.
- **The path reaches the origin as you wrote it.** It was taken from `URL.path`, which decodes
  escapes and drops a trailing slash, so `/files/a%2Fb` arrived as `/files/a/b` and `/users/` as
  `/users`. Section 8.1 requires the escaped path as sent.
- **A pair response is checked.** A pair id the client did not ask for ended pairing early as
  though it had succeeded, a missing one went unnoticed until its first request, and a secret that
  was not base64 became an empty secret. Each is now a pairing failure, as on Android.
- **No network is no longer mistaken for a relay 503.** A control-plane call that got no response
  was coded "503", which recovery read back as the relay's status.
- **A quiet event stream lasts as long as the relay keeps it open.** The default configuration
  inherited `.ephemeral`'s 60-second `timeoutIntervalForRequest`, under the relay's own 90-second
  idle limit, so a stream with a gap of a minute failed on iOS and not on Android. It is now 300
  seconds (`URLSessionRelayHTTPClient.relayIdleTimeout`). A configuration you pass is unchanged.
- **Cancelling or timing out a transfer stops it.** A cancelled task, or the `timeout:` of
  `downloadFile` and `openServerSentEventStream`, ended the call but left the transfer running to
  the end, holding its pair. Cancelling the task now cancels that one upload, download or stream
  opening and frees its pair. A non-positive `timeout:` now throws `invalidConfiguration`, not
  `operationTimedOut`.
- **Responses carry the URL you requested.** `response.url` was the relay's address on every path.
- **A download's headers are the origin's.** The relay hop's `Content-Type` (always octet-stream)
  and `Content-Length` (the frame's) leaked into the response when the origin sent none. A proxy's
  refusal of a download (a 413, say) no longer discards the pair, and a request that cannot be
  prepared reports why rather than `requestPreparationFailed`. An upload's response now includes a
  `Set-Cookie` the relay moved onto the real response.
- **A relay that advertises frames larger than 64 KiB is read correctly.** The response readers
  kept a 64 KiB bound instead of the relay's `maxFrameBytes`, so every response from such a relay
  would have been refused. Eclypses-hosted relays advertise exactly 64 KiB, which hid it.
- **A refusal whose `X-MTE-Relay-Error` header was lost still recovers.** The code's registry
  default applies, as on Android: a bare 470 replaces its pair. Codes whose default is to surface
  them, such as a proxy's 502, are unchanged.
- **`pathnamePrefix` spellings name one relay.** `relay`, `/relay` and `relay/` keyed three hosts,
  each pairing its own pool; and the framed request now goes to `<prefix>/`, section 9's `POST /`
  under the mount. Android 5.3.1 adopts this meaning of the prefix, which iOS has always had.
- **A long sleep no longer costs a request per pair.** After more than the relay's
  `sessionTimeoutSeconds` without a refresh (a device asleep, an app suspended) the relay has
  deleted the pool, and each pair failed one request with 470. The client now notices on the next
  request or keep-alive, hands the old pairs back and pairs new ones under the same client id. It
  measures on `ContinuousClock`, which counts sleep.
- **The token is refreshed before it expires (section 10).** Nothing renewed it, so after the
  relay's `tokenMaxAgeSeconds` (24 hours on Eclypses-hosted relays) keep-alives and pairing were
  refused. The client calls auth with its token at 80% of its life and keeps its client id and pool.
- **`rePairwithRelayServer` hands the old pairs back at once**, rather than on a keep-alive tick it
  is about to restart. **`adjustRelaySettings` pairs once**, not twice.
- **Frame reading is linear.** Each frame removed itself from the front of the buffer, copying
  everything behind it.

### Removed
- Internal code nothing called: a header-stripping policy whose tests passed while production
  never stripped (the registry passes `Set-Cookie` and `X-Mte-Plain-Forwarded` through, as Android
  and the browser do), and about fifteen unused helpers, constants and properties.

### Changed
- README: `X-MTE-Relay-Route` is described as what frame v2 makes it, the client id, and the
  settings table explains that `keepAliveInterval` is derived from the relay.
- README: `minPairs` tops up free pairs in the background; it does not re-pair the pool back to
  `basePairs`, which the README said.


## [5.3.0] - 2026-09-30

### Added
- **Relay discovery.** The auth response's `relay` object is read on every auth, so the client
  adapts to what a domain actually accepts. Parsing never fails and unknown fields are
  ignored: a relay without discovery leaves behaviour exactly as it was.

  Session start fails, naming both sides, when the relay speaks a newer frame protocol, does
  not accept the session's encode type, or expects a different Kyber strength. All three
  already failed — as a generic pairing error that said nothing about the cause.

- **Pass-through routes are reachable.** A route the domain lists in `pass_through_routes` is
  sent as an ordinary HTTP request, with no frame and no pair reserved. Previously every
  request became a frame the relay does not decrypt for such a route, so they could not be
  reached at all. Pass-through removes the MTE framing, not the proxying: the origin still has
  to serve the route.

- **An oversized request fails before anything is sent**, raising
  `RelayClientError.requestTooLarge` with the size, the limit, and which of the two was
  measured. The limit applies to the **encrypted frame**, not the caller's body — measured
  against a live relay, a body sized exactly at the limit is answered with a 413, because the
  frame around it is larger. A file upload is checked against the length it will declare,
  before a byte is read from disk. **This bounds file streaming**: streaming keeps the file out
  of memory, it does not exempt it from the limit.

- **The relay's timing is adopted.** The keep-alive interval becomes a third of the server's
  `sessionTimeoutSeconds`, clamped to 60-600s, where the caller set no settings of their own.
  A caller who did set an interval keeps it and is warned once if it is longer than the
  server's timeout allows.

- **Warnings when the server's configuration and the client's disagree**, each once per subject
  per session: a header sent unencrypted that the relay will not forward to the origin, cookies
  disabled against a relay that forwards them, a relay reporting no streaming support, and a
  pair pool larger than the relay allows. `RelayWarnings.enabled` silences them; they are on by
  default because the conditions are otherwise silent and surface far from their cause.

- `x-mte-plain-forwarded` is stripped before the caller sees a response, alongside
  `Set-Cookie`. It is the relay describing what it merged from the plain hop, never something
  the origin sent.

### Fixed
- `rePairHost` no longer starts a keep-alive loop when the re-pair throws, which left a timer
  running for a host with no usable pairs.
- `X-MTE-Relay-Client` is now reserved, as it already was on Android: listing it in
  `unencryptedHeaders` throws. Sent in plain, it tells the relay the request came from another
  relay, and the relay then skips the cookie merge — cookie forwarding lost without a word.

### Changed

- **Breaking wire change: the frame carries path and headers in one metadata section, as JSON.**
  Requests used to pack a binary `[pathLen][path][headersLen][headersJSON]` structure into the
  encrypted metadata section, while responses left that section empty and carried headers in a
  separate Head Flag section that requests never used. There is now one place in both directions:
  the metadata section, holding a JSON object of `path` and `headers`. The Head Flag byte and its
  length and blob are gone, and every reader requires the section to end exactly at
  `5 + ProtoLen`, so a peer still writing that byte is rejected outright rather than misparsed.
  Matches the relay server from `develop` at `95e90b6`; against such a relay the previous format
  fails every framed request with `400 Invalid MTE request frame`.

- **The three response-frame parsers are now one.** `RelayResponseDecoder`, `FileStreamDownload`
  and `RelayServerSentEventStream` each carried their own byte reader, metadata struct and parse
  function — the same logic three times. They had already drifted: only two of the three stripped
  relay-only headers from what they handed the caller, so a `Set-Cookie` inside a frame reached
  the caller on the file-download path and not on the other two. All three now use `RelayFrame`,
  which is also the first frame code in this package with tests over its bytes.

- **Streamed uploads now set the frame's Stream Flag, and are no longer size-capped.**
  `maxRequestBodyBytes` caps only the request bodies the relay *buffers*: with the stream flag set
  it decrypts chunk by chunk straight into the origin and never measures the body. This client was
  sending chunked uploads with the flag clear, so the relay buffered every upload in memory and
  applied the cap to it — and this client then enforced that same cap locally, before reading a
  byte off disk. Both checks are gone from the upload path. The cap still applies to ordinary
  buffered requests, measured against the whole frame rather than the caller's body.

- Metadata size is checked before the encode call, against the relay's own bounds (61439 bytes
  under MKE, 7168 under standard MTE). Encoding first and rejecting after would leave this
  client's encoder one operation ahead of the relay's decoder, desyncing the pair.

- **An invalid HTTP header name is now rejected when the frame is built**, naming the header,
  rather than being encrypted and sent. These names are set on the relay's *upstream* request, so
  an invalid one produced a clean-looking frame and a bare `502 Upstream request failed` with
  nothing to say which header caused it. The Android demo app shipped `"Content-Transfer-Encoding:"`
  — one trailing colon — and every file upload failed at every size, which read as a relay outage
  for long enough to be worth preventing here too.

- **The decoder's default sequence window is now -63, was 0 (breaking for decode behaviour).**
  This client built decoders with a bare `MteMkeDec()`, giving strict sequencing, while the
  Android client uses -63 and every v5 relay observed reports -63. iOS was therefore stricter
  than the relay advertises and stricter than the other mobile client, and would reject a
  sequence gap both consider acceptable. Changed deliberately for parity.

  A value the relay reports in discovery is adopted over this default, so against a v5 relay
  the server decides. The default applies only to a relay that states nothing.


- **A relay response that is not a frame no longer reports itself as an SSE failure.** Every
  request rides the streaming core since the convergence, not only event streams, so a plain
  `dataTask` POST that the relay answered 400 surfaced as
  `serverSentEventsSetupFailed("Unexpected SSE relay response status: 400")` — the status right
  and everything else about the sentence misleading. It is now `relayRejectedRequest(statusCode:)`.
  The caller still does not receive the relay's explanatory body, which the client guide asks for;
  that is filed in `dev_docs/UPCOMING_UPDATES.md` with the reproduction.

### Removed

- **`preventStreaming`**, from `Relay.request`, `Relay.dataTask`, `Host` and the request builder.
  It does not exist in the relay server — no occurrence anywhere in the `mte-relay` repository at
  `95e90b6` — and it was writing the frame's Stream Flag byte, whose real meaning is "the body is
  an MKE chunk stream". Sending it with a GET now earns a 566, and with a POST makes the relay
  read a single encoded blob as a chunk stream. Nothing called it. Both this README and the
  quick-start described it, differently and both incorrectly.

- **`RelayHeaderCodec.swift`** — `formatMteRelayHeader`, `parseMteRelayHeader`, `RelayOptions`
  and `EncoderType`. The V4 comma-separated `x-mte-relay` header, replaced by the binary frame in
  v5 and referenced by nothing but its own tests since.

- **`RelayClientError.serverSentEventsSetupFailed`** (public API). Once a rejected request
  stopped being described as an SSE failure, nothing threw it. A public error case that can
  never occur tells customers to handle an impossibility.

- **`RelayClientError.serverSentEventsMalformedStream` and `.serverSentEventsBufferLimitExceeded`**
  (public API). The transport delivers raw bytes and no longer parses event streams, so nothing
  can throw either. A `catch` naming them no longer compiles; delete it, since it never fired.

- **`FileManager.sizeOfFile(atPath:)`** (public API), a library helper that had leaked onto
  Foundation's `FileManager` in every app that imports `Relay`. Nothing called it.

- **`RelayError` and `RelayStatus`** (public API). Neither was thrown, returned or read anywhere;
  `RelayClientError.from(_:)` carried an unreachable branch converting `RelayError`. Handle
  `RelayClientError`, which is what the library throws.

- Dead members of `Host`: `writeFile`, `cancelUploadOperation`, `cancelDownloadOperation` and an
  unused `responseDecoder` property. The two cancel helpers were also subtly wrong — unlike
  `cancelAllStreamingOperations` they never finalized the reserved pair, so wiring them up as-is
  would have leaked one per cancelled transfer.

### Added
- **Every relay call now goes through the injected `RelayHTTPClient`.** `Relay(httpClient:)`
  previously did nothing: pairing used `URLSession.shared` and the buffered, SSE, upload and
  download paths each built their own `URLSession`. Supplying a client now actually controls
  relay traffic. The protocol gained `makeStreamingSession(delegate:delegateQueue:)`, because
  `URLSession` accepts a delegate only at construction and the streaming paths need one; a
  conforming type must build it from the same configuration as `data(for:)`.

- **Cookies ride every relay call, on by default.** Auth, pairing and every request share one
  cookie store, which is what keeps a load balancer's affinity cookie on the wire and lets a
  cookie-authenticated origin work through the relay untouched by application code. The
  default configuration is `.ephemeral`, so relay cookies are kept in memory, separate from
  `HTTPCookieStorage.shared`, and never written to disk.

  Control it with a `URLSessionConfiguration`: pass one based on `.default` to share cookies
  with the rest of your app, or set `httpShouldSetCookies = false` to send none. There is no
  library flag for this — the platform's own setting says it already.

- **Keep-alive.** The client now tells the relay its pairs are still in use, on the interval
  `keepAliveInterval` has always described. That setting was public and validated — 60 to 600
  seconds, rejected outside that range — and nothing acted on it: there was no
  `/api/mte-keepalive` call anywhere in the library. A client that went quiet returned to
  pairs the relay had expired and paid for a re-pair on its next request, or got a repair
  status to recover from. The Android client has had this since 5.0.0.

  All of a host's pairs are touched, in use or idle; an idle pair is the one at risk. A
  failed keep-alive is logged and swallowed — it is not a reason to fail anything the caller
  asked for, and the next request repairs the session if it must. The loop is replaced rather
  than duplicated on a re-pair, and cancelled when the host goes away.

- **Sticky-session routing token.** The relay mints an opaque token at auth and returns it in
  `X-MTE-Relay-Route`; the client now stores it for the session and echoes it on auth, pairing
  and keep-alive, and sends the id of the pair in use on every request frame. A layer 7 load
  balancer hashes on that header to keep a client on the replica holding its pair state.
  Nothing to configure. Against a relay that mints no token the client sends none and behaves
  exactly as before.

### Fixed
- **Control-plane responses discarded every header.** `PairingHelper.call` returned an
  always-empty `RelayHeaders`, so nothing the relay said in a response header could be seen —
  including the routing token it mints at auth. It now returns the real headers, lower-cased.
  `RelayHeaders` is deleted; it was never populated with anything.

- Removed a `print(">>> deinit Host")` that wrote to standard output of every app using the
  library.

### Changed
- `Set-Cookie` arriving inside a decrypted response frame is dropped rather than surfaced to
  the caller. A v5 relay with the cookie feature puts it on the real HTTP response, where the
  cookie store handles it; one inside the frame comes from a relay that does not, and handing
  it up would present a cookie that nothing will ever send back. A `Set-Cookie` on the real
  response is untouched — the caller would have seen that without the relay.


### Changed
- **`headersToEncrypt` is now `unencryptedHeaders`, and its meaning is inverted
  (breaking).** Every caller header is encrypted by default; the list now names the
  headers to leave unencrypted on the hop to the relay, for infrastructure between
  the app and the relay to read. A V4-style list ported unchanged would expose
  exactly the headers it used to protect — see the migration guide. In most cases
  the argument can simply be dropped.

  The old parameter had also stopped working: it was declared in 26 places and read
  in none, so every header was encrypted regardless of what a caller passed.

- `["*"]` exposes every eligible header. It does not disable encryption — the body,
  the path, and the reserved names below stay encrypted.

- `Content-Type`, `Content-Length`, `Host` and `X-MTE-Relay-Route` are reserved and
  always encrypted. Listing one throws `RelayClientError.invalidConfiguration`
  rather than being silently ignored, as does an empty name, an invalid header-name
  character, or `"*"` alongside other entries. Validation runs before auth, pairing
  or a pair reservation.

- `unencryptedHeaders` is now honoured on `uploadFileStream`, `downloadFile` and
  `openServerSentEventStream`. It was previously documented as reserved and ignored
  on the upload path, and was in fact never passed to the streaming request builder
  at all.

### Added
- `RelayClientError.invalidConfiguration(String)` for caller-supplied options that
  cannot be honoured.

### Fixed
- Frame length fields used the trapping `UInt16(_:)` initializer, so an oversized
  section crashed the host application. They now throw and name the section and its
  size. The encrypted headers section is the realistic overflow, since it carries
  every header the caller did not expose.
- Pair-response nonces are used verbatim; a client-side mask has been removed. See
  the cross-project nonce rule.

## [5.2.1] - 2026-08-26

### Fixed
- The keychain hint for `errSecMissingEntitlement` led with "missing the Keychain
  Sharing entitlement". Ad-hoc code signing is the actual fix and no entitlements
  file is required, so the message sent developers to add an entitlement they do
  not need. It now leads with the unsigned-build cause and keeps the entitlement
  as the fallback for an app that is already signed.

### Added
-

### Changed
-

### Fixed
-


## [5.2.0] - 2026-08-26

### Added
- `RelayMultipartWriter` — an **opt-in** `multipart/form-data` body writer for
  streamed uploads. `uploadFileStream` hands your delegate an `OutputStream` and
  encrypts whatever you write to it; the body format is yours to choose, and the
  relay imposes none. This exists for callers uploading to an endpoint that wants
  multipart and who don't already have a writer. It owns the boundary, framing
  and `contentLength` together, because `uploadFileStream` requires a
  `Content-Length` matching the total unencrypted body — framing included — and
  computing that separately from the framing is the usual way it goes wrong. The
  file is read in chunks and never held in memory in full.

### Changed
- Keychain failures now report their `OSStatus` and land on the documented
  `RelayClientError.statePersistenceFailed` instead of a generic string error.
  Previously `KeychainError` had no `LocalizedError` conformance, so
  `localizedDescription` rendered as `(Relay.KeychainError error 0.)` — the case
  index, with the status the enum was already carrying discarded. The three
  statuses worth explaining are now spelled out: a missing entitlement or unsigned
  build, a locked device, and a cancelled request.

### Removed
- The V4 keychain migration path. V4 and V5 are wire-incompatible and are not run
  against each other, so a V5 client never encounters a V4 record.
  `LegacyStoredHost`, `migrateLegacyStoredHostIfNeeded`, the `StoredPair` model
  and the already-dead `MteHelper.getPairDictionaryStates()` are all gone. No
  public API is affected.

## [5.1.0] - 2026-08-11

> Backfilled from commit history.

### Changed
- **Module and public types renamed (breaking).** SPM package/product/target
  `MteRelay` -> `Relay`; consumers change `import MteRelay` to `import Relay` and
  the product reference from `MteRelay` to `Relay`. The package *identity* is
  URL-derived and unchanged, so `.product(package: "mte-relay-client-ios")` stays
  as-is. Public type names are unaffected.


## [5.0.1] - 2026-08-05

> Backfilled from commit history.

### Fixed
- `Package.swift` resolved `mte-client-ios` through a local-sibling path, which
  only worked on a machine with the sibling checked out. It now resolves by URL,
  so the package is consumable from a clean clone.
- The clean-orphan publish step is re-runnable rather than failing on a second
  attempt.

### Note
- `autoRetryAfterDecodeFailure` never shipped. It was added to
  `RelayHostSettings` during 5.0.0 development and retired on 2026-07-16, before
  5.0.0 was released on 2026-07-28 — it is present in no tagged version. The
  5.0.0 entry above previously listed it under Added; those lines have been
  removed so the entry describes what actually shipped. Code written against a
  pre-release 5.0.0 snapshot may reference it; drop the setting, and treat a
  token-mismatch decode failure on upload/download as a retryable error the app
  re-issues.


## [5.0.0] - 2026-07-28

### Added
- Added `RelayClientError.pairCapacityExhausted(Int)` — thrown when all pairs are checked out and no pair becomes available within `acquisitionWaitTime`; the associated value is `maxPairs`.
- Added `RelayClientError.pairReplaced(Int)`, `pairReplaceFailed(Int)`, `fullRepairSuccess(Int)`, `fullRepairCatastrophic(Int)` — typed recovery-result cases surfaced from per-pair and full-repair paths; associated value is the relay HTTP status code that triggered the repair.
- Added `RelayClientError.relayStatus(Int, String?)` — surfaces unhandled relay server status codes with an optional message.
- Added `openServerSentEventStream(with:headersToEncrypt:pathnamePrefix:timeout:) async throws -> RelayServerSentEventOpenResult` to `Relay` — opens a relay-backed SSE stream; multiple streams may be active concurrently per host.
- Added `cancelServerSentEventStream(relayServerUrlString:streamId:pathnamePrefix:) async throws` — cancels one active SSE stream by `streamId`; no-ops if the stream is unknown.
- Added `cancelStreamingOperations(relayServerUrlString:pathnamePrefix:) async throws` — cancels all active upload/download streaming operations for a relay origin.
- Added `relaySettings(serverUrl:pathnamePrefix:) async throws -> RelayHostSettings` — retrieves the current per-host settings.
- Added `RelayServerSentEventDelegate` protocol with `relayServerSentEventDidReceiveResponse`, `relayServerSentEventDidReceiveData`, and `relayServerSentEventDidComplete` callbacks, all keyed by `streamId: UUID`. Default no-op extension provided.
- Added `RelayServerSentEventOpenResult` struct (`streamId: UUID`, `response: URLResponse`) — return value from `openServerSentEventStream`.
- Added `RelayHostSettings` struct — per-host configuration value type replacing individual settings parameters. Fields: `streamChunkSize`, `minPairs`, `basePairs`, `maxPairs`, `keepAliveInterval`, `acquisitionWaitTime`.
- Added `RelayHostSettingsStore` actor — manages per-host `RelayHostSettings` instances internally.
- Added `keepAliveInterval` to `RelayHostSettings` (default 300 s, range 60–600 s) — controls relay keep-alive ping cadence per host.
- Added `acquisitionWaitTime` to `RelayHostSettings` (default 1.0 s) — maximum time to wait for a free pair when the pool is fully in-use.
- Added `minPairs` and `basePairs` to `RelayHostSettings` (defaults 5 and 8) — dynamic pool lower bounds; pool repairs to `basePairs` when available count drops below `minPairs`.
- Added `maxPairs` to `RelayHostSettings` (default 15) — hard upper limit on the concurrent pair count per host.
- Added typed current error surface `RelayClientError` for non-streaming API and pairing/request error mapping.
- Added `RelayRequestBuilder` to centralize relay request/frame preparation.
- Added `HostSessionRegistry` actor to isolate per-origin host/session resolution.
- Added `RelayResponseDecoder` to centralize non-streaming relay response decode orchestration.
- Added `HostPairingCoordinator` to centralize host pairing setup and restoration orchestration.
- Added `HostRepairCoordinator` to centralize pair-repair retry decision/state logic.
- Added `HostStreamRetryState` to centralize streaming retry task state and progression rules.
- Added `HostSession` to represent explicit per-origin relay session state.
- Added async APIs on `Relay` for simplified app-side streaming download usage.
- Added optional timeout controls to async streaming download and SSE APIs.
- Added explicit cancellation controls for async streaming operations, including relay-level cancel-all by server origin.
- Added `StreamingRelayStatusHandler` for unified relay-status classification across streaming and SSE recovery paths.
- Added `PackageLogger.traceEnabled` flag and `trace(from:message:)` convenience method for opt-in `[TRACE]`-prefixed debug-level log lines.
- Added `Pair.traceStateSnapshot()` returning encoder/decoder state fingerprints for diagnostics without holding the state lock.

### Changed (Breaking)
- **BREAKING:** Minimum iOS deployment target raised from **14.0 to 16.0**.
- **BREAKING:** `dataTask(with:headersToEncrypt:pathnamePrefix:)` now returns `(Data, URLResponse)` via `async throws` — the old completion-handler closure overload is removed.
- **BREAKING:** `uploadFileStream(request:headersToEncrypt:pathnamePrefix:)` is now `async throws -> (Data, URLResponse)` — the old synchronous-throws variant is removed.
- **BREAKING:** `downloadFileStream(request:downloadUrl:headersToEncrypt:pathnamePrefix:)` is **removed** — replace with `downloadFile(with:to:headersToEncrypt:pathnamePrefix:timeout:) async throws -> URLResponse`.
- **BREAKING:** `adjustRelaySettings(serverUrl:pathnamePrefix:newStreamChunkSize:newPairPoolSize:persistPairs:)` is **removed** — replace with `adjustRelaySettings(serverUrl:settings:)` or `adjustRelaySettings(serverUrl:pathnamePrefix:settings:)`.
- **BREAKING:** `RelayResponseDelegate` protocol (`relayResponse(success:responseStr:errorMessage:)`) is **removed** — non-streaming results are delivered via async/throws return values.
- **BREAKING:** `persistPairs` setting is **removed** from `RelayHostSettings` and from all `adjustRelaySettings` overloads — pair state is no longer persisted to the keychain.
- **BREAKING:** `rePairwithRelayServer` first-argument label is now `relayServerUrlString:` — bare positional call sites must add the label.
- Updated `adjustRelaySettings` to validate `keepAliveInterval` (must be 60–600 s) and all `minPairs`/`basePairs`/`maxPairs` ordering constraints.
- Updated `Relay` and `Host` non-streaming flows to remove status-callback coupling and surface failures via async throws.
- Updated relay response-header parsing to throw typed relay errors instead of string errors.
- Refactored `Host` to consume extracted request/frame preparation, response decode, pairing setup, and repair-decision components.
- Refactored `HostSessionRegistry` to store and resolve explicit `HostSession` models with access metadata.
- Updated `FileStreamUpload.processResponse` to delegate to `RelayResponseDecoder` for unified frame/header/body decryption.
- **BREAKING:** MTE core is no longer embedded in this repository — it is now provided by the standalone [`mte-client-ios`](https://github.com/Eclypses/mte-client-ios) Swift package (MTE **4.2.1**), consumed as the `MteClient` product. `Package.swift` resolves it via a dual pattern: the checked-out sibling package during local development, otherwise the published GitHub package (`from: "4.2.1"`); relay is now publicly resolvable via SPM. The MTE core was upgraded from 4.1.0 to 4.2.1 (reduced `MTE_TOKBYTES` from 16 to 8; ECDH key exchange superseded by Kyber).
- Made `MteKyber` size/info query methods `static` — these wrap stateless C functions and do not require an instance.
- Updated host persistence to retain host-scoped client identity only; persisted pair-state restoration has been removed.
- Updated `release.sh` configuration to target current project structure.

### Removed
- Removed CocoaPods support (`MteRelay.podspec`); the package is distributed via Swift Package Manager only. Existing `v4.x` CocoaPods pins are unaffected — they continue to resolve against their original tags.

### Fixed
- Removed unused `RelayResponseDelegate` protocol after decoupling non-streaming status notifications.
- Fixed encoder/decoder state being saved before status check in `Pair` — `saveState()` is now called only after `checkMteStatus()` succeeds, preventing corrupt state from being persisted on encode/decode failure.
- Fixed `RelayResponseDecoder` response-header parsing to decode from raw bytes instead of a UTF-8 string, preventing round-trip corruption on binary-encoded header payloads.
- `Host` now automatically re-pairs and retries once on `mte_status_token_does_not_exist` decode errors instead of surfacing a hard `decodingFailed` error.
- `PairingHelper` now masks `encNonce` and `decNonce` with `0x7FFFFFFFFFFFFFFF` to clamp values to the signed-63-bit range, preventing overflow on server implementations that treat nonces as signed integers.
- `PairingHelper` now resets `Settings.clientId` on 559–569 server responses so the next pairing cycle is treated as a fresh client registration.
- `PairPool.moveToAvailable` now deduplicates before appending, preventing duplicate pair entries in the available pool.
- Fixed streaming download cleanup to release the correct pair ID on early response/parse failures, preventing leaked pair reservations.
- Fixed streaming download response handling to parse relay frame metadata incrementally, decode framed headers before starting body decrypt, and feed only framed body bytes into chunked decrypt/write.
- Fixed manual re-pair to refresh stale relay client sessions by re-verifying the relay before retrying pair creation.
- Fixed download completion to report an invalid relay response instead of crashing if framed metadata or decrypt state was never established.
- Fixed relay SSE cancellation/session cleanup so cancelled streams finalize their reserved pair exactly once and completed sessions are always removed from active SSE bookkeeping.
- Removed an unreachable `catch` branch in `FileStreamDownload` to reduce build warning noise.
- Replaced package-local retroactive conformance (`String: Error`) with a dedicated wrapper error type, removing build warnings.


## [4.6.0] - 2026-03-10

### Added
- Added `preventStreaming` flag (5th field) to `RelayOptions` and the MTE-Relay header codec (`RelayHeaderCodec.swift`). When `true`, signals the relay server to disable streaming and redirect the request for non-standard processing.
- Added `preventStreaming: Bool = false` optional parameter to `Relay.dataTask` (both overloads). Defaults to `false` if omitted; always implicitly `false` for streaming upload/download calls.

### Fixed
- Fixed inverted wire encoding of `preventStreaming` in `RelayHeaderCodec.swift` so `true` serialises as `"1"` and `"1"` parses back as `true`, consistent with all other flag fields and server expectations.


## [4.5.3] - 2026-02-20

### Fixed
- Removed unsupported `@retroactive` attribute usage in `Classes/MteRelay/Helpers/Extensions.swift` to restore compatibility with Azure-hosted Xcode/Swift toolchains.


## [4.5.2] - 2026-02-20

### Fixed
-


## [4.5.1] - 2026-02-20

### Changed
- Updated `azure-pipelines.yml` preflight toolchain detection to resolve Xcode via `xcode-select` first, then fallback to installed `/Applications/Xcode*.app` paths for better Azure agent compatibility.

### Fixed
- Added clearer preflight diagnostics when no valid Xcode toolchain is discovered.


## [4.5.0] - 2026-02-20

### Added
- Added deterministic XCTest suite with layered fixtures/fakes, protocol contract coverage, callback boundary coverage, and throughput edge scenarios.
- Added `scripts/generate_coverage.sh` and `scripts/verify_coverage.sh` with configurable `MIN_LINE_COVERAGE` threshold enforcement.
- Added `dev_docs/TESTING.md` with test architecture, reusable patterns, commands, coverage behavior, and CI branch rules.

### Changed
- Updated `azure-pipelines.yml` indentation/structure and hardened CI execution with YAML linting, dynamic iOS simulator selection, PR trigger handling, and develop-only coverage verification.
- Extracted relay header codec helpers into `RelayHeaderCodec.swift` for cleaner testability.
- Updated `Package.swift` to include explicit macOS platform metadata and added SPM test target wiring.
- Updated `release.sh` with stricter release preflight checks plus local/remote tag collision guards.

### Fixed
- Fixed local/CI coverage workflow for iOS-binary-linked package by using xcodebuild simulator test execution plus xccov reporting.


## [4.4.10] - 2026-01-14

### Changed
- Updated README to be comprehensive implementation guide.


## [4.4.9] - 2026-01-07

### Fixed
- Changed release.sh to provide correct guidance to tag and push release.sh commit to remote.


## [4.4.8] - 2026-01-07

### Added
- Added dev_docs directory with library context and release steps.
- Added release.sh script to automate version bumping and changelog rotation.

### Changed
- Changed azure-pipelines.yml to remove dev_docs directory and release.sh upon push to public GitHub.


## [4.4.7] - 2025-11-01

### Added
- Copied code from eclypses-aws-mte-relay-client-ios.

### Changed
- Something wrong with tag 4.4.6. Bumped version to 4.4.7.

### Fixed
- Client can be utilized as a Swift Package or a CocoaPod now.


## [4.4.6] - 2025-11-01

### Added
- Copied code from eclypses-aws-mte-relay-client-ios.

### Changed
- Put files in commonly-used structure (Classes, etc.).
- Edited podspec and Package.swift to conform to new structure.

### Fixed
- Client can be utilized as a Swift Package or a CocoaPod now.


## [4.4.3] - 2025-10-28

### Changed
- Updated MteRelay.podspec to produce a single MteRelay module.


## [4.4.2] - 2025-09-04

### Changed
- Updated MteRelay.podspec to produce multiple modules.


## [4.4.1] - 2025-09-03

### Changed
- Updated MteRelay.podspec to remove commented code.


## [4.4.0] - 2025-09-03

### Added
- MteRelay.podspec.


## [4.3.4] - 2025-05-12

### Changed
- Downgraded iOS Target to v14.


## [4.3.3] - 2025-05-12

### Added
- Check for Trial Version with warning.

### Changed
- Set default pairPoolSize to 5.

### Fixed
- Fixed null exception where we tried to remove non-existent storedHost.
- Removed debug comments.


## [4.3.2] - 2025-05-01

### Fixed
- Fixed issue where we were prematurely discarding extra pairs before we were finished with them.


## [4.3.1] - 2025-05-01

### Added
- Improved thread safety in FileStream operations.
- Added Apple Unified Logging functionality with public static functions to toggle `Relay.writeLogToFile`, `Relay.readFile`, and `Relay.clearFile`.
- Added Relay Version to Settings.

### Fixed
- Out-of-sequence errors in FileStream operations.


## [4.3.0] - 2025-04-29

### Added
- Improved thread safety in FileStream operations.
- Added Apple Unified Logging functionality.
- Added Relay Version to Settings.

### Fixed
- Out-of-sequence errors in FileStream operations.


## [4.2.0] - 2025-04-02

### Added
- `downloadFileStream` now provides progress data via `fileStreamCompletionDelegate` when a `Content-Length` header is found in the response.

### Changed
- The `setSettings` functions are now private, replaced with new public `adjustRelaySettings` functions for modifying relay settings.
- The `getRequestBodyStream` delegate no longer returns an `Int` (`bytesReadFromApp`).
- The `rePairWithRelayServer` function now returns response data via `RelayResponseDelegate`.

### Fixed
- Ensured `pathnamePrefix` is fully functional across all applicable requests.


[5.0.0]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v5.0.0
[4.6.0]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.6.0
[4.5.3]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.5.3
[4.5.2]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.5.2
[4.5.1]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.5.1
[4.5.0]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.5.0
[4.4.10]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.4.10
[4.4.9]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.4.9
[4.4.8]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.4.8
[4.4.7]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.4.7
[4.4.6]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.4.6
[4.4.3]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.4.3
[4.4.2]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.4.2
[4.4.1]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.4.1
[4.4.0]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.4.0
[4.3.4]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.3.4
[4.3.3]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.3.3
[4.3.2]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.3.2
[4.3.1]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.3.1
[4.3.0]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.3.0
[4.2.0]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v4.2.0

[5.2.0]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v5.2.0

[5.2.1]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v5.2.1

[5.3.0]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v5.3.0

[5.3.1]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v5.3.1

[5.4.0]: https://github.com/Eclypses/mte-relay-client-ios/releases/tag/v5.4.0
