# Snapper iOS — architecture

This document captures the design decisions a reader would otherwise need to reverse-engineer from the code. It complements the source-level doc comments rather than replacing them.

## Concurrency posture

- **Swift 6.0 strict concurrency** throughout. Production `@unchecked Sendable` boundaries include the lock-protected `BackendURLStore` and generated `AnyCodable`; test fakes also use explicit synchronization where needed.
- Auth and WebSocket state live on `@MainActor`. UI binds to them directly via `@EnvironmentObject` without crossing actor boundaries.
- `DeviceRegistrationService` is a Swift `actor`. APNs token + login state arrive on different async paths; the actor serializes the handshake so a registration POST only fires when both inputs are present.
- `EnvelopeMinter` is `@MainActor` (single mint sequence per app session). Tests inject a deterministic `Provenance` so the per-attempt `publicId` / `sequenceId` are reproducible.

## Networking layer

### REST (`APIClient`)

- Shared `transport` core for REST requests, with separate response handling in generic `request<T: Decodable>`, `requestWithFractionalSecondsDates`, and the AI-review methods.
- One-shot 401 handling: on `401`, refresh the session, then replay the original request once. A second 401 forces logout and routes the UI to `LoginView` via `SnapperApp`'s `isAuthenticated` observer. Every request first takes one session snapshot from `AuthService`: a `SessionPin` (session epoch, refresh generation and backend) together with the URL on that backend and the CSRF token, read from the same cookie jar the request uses; cookies themselves stay with URLSession's automatic handling. Recovery is pinned to it: the refresh is pinned to it, the replay carries the original pin and is built only in the same step that confirms the pin is still current, a replay answer that arrives after the session changed is dropped, and the logout is skipped once the session has been replaced or the caller was cancelled. A late 401 therefore never refreshes, replays against or logs out the session that took over.
- Mutating requests attach `X-CSRF-Token` from the matching `csrf_token` cookie in the request session's cookie jar. Login, refresh, and logout stay server-exempt and do not flow through this client.
- `encodePathSegment` encodes path segments against the RFC 3986 unreserved character set. `querySuffix` applies the same encoding to query names and values for P&L, candle-cache, and alert-history requests, including opaque cursors. `fetchCandles` builds its query separately with Foundation's `URLComponents` and `URLQueryItem`.
- ISO-8601 date encoding/decoding on both sides — backend Pydantic models expect ISO strings, not Unix timestamps.

### WebSocket (`WebSocketManager`)

- Connection state machine: `disconnected → connecting → authenticating → connected → (error | authFailed | disconnected)`. `.authFailed` is terminal — only logout can leave it.
- Reconnect: exponential backoff `[base * 2^n, base * 2^n * 1.3]` with a 300s ceiling. No hard attempt cap so a phone returning online after a long offline period recovers without user intervention.
- Stale-task guard around every async suspension in the receive loop — when a reconnect wins the race, the older task's late `receive()` does not corrupt the newer connection's state.
- Proactive `ws_token` refresh fires at 80% of the token's TTL so a refresh round-trip is in flight before the server-issued token actually expires.

### Envelope provenance (`EnvelopeMinter`)

- Mirrors the cross-platform contract the bridge enforces (`integrations/snapper-mcp/src/envelope.ts`):
  - Per-app **session_id** (stable for the app's lifetime; backend gap detection uses it to scope sequence-number expectations).
  - Two **independent counters** — control (commands) and telemetry (heartbeats / metrics) — so a flood of telemetry frames never fragments the control sequence.
  - Per-frame **publicId** (UUID v4) + millisecond-precision ISO-8601 **timestamp**.
- All iOS-originated commands stamp provenance before send. The backend handler strips and re-mints provenance on its side, but the iOS-side stamping keeps the gap detector happy and gives the client traceable correlation ids.

## Auth flow

- Cookie-based (`URLSession.shared` cookie jar). Login `POST /api/auth/login` sends username/password inside the typed request envelope; the backend sets `access_token`, `refresh_token`, and `csrf_token` cookies.
- Refresh: `POST /api/auth/refresh` returns a new `ws_token` (used by `WebSocketManager`) plus rotated auth cookies. Concurrent refresh callers share one in-flight task.
- Logout: `POST /api/auth/logout` invalidates the session server-side; client-side state is cleared regardless.
- Redirects: auth requests (login, refresh, restore, logout) go through `URLSession.authData(for:)` and never follow a redirect, because the backend never redirects them. Every other REST call goes through `URLSession.sameOriginData(for:)`, which follows same-origin redirects and refuses one to another scheme, host or port. In both cases a response whose final URL has another origin is rejected before its body or cookies are used. Auth requests send and store cookies themselves, only after these checks and only while the request still owns the session, so neither a refused response nor a refresh that a logout superseded can change the stored session. A refused refresh is transient: REST calls fail without logging out, and the WebSocket drops the socket and reconnects with backoff, stopping after three refusals in a row until the next foreground or backend change. A refresh that a login, logout or backend change superseded is dropped without logging out, whether it succeeded, failed in transport or got an HTTP error, and so is every caller that shared it or was cancelled while waiting for it: REST calls fail that one request and the WebSocket reconnects. Refresh work is pinned to its session when it starts and goes only to that session's backend; a wallet selection waiting on a superseded refresh never sends its wallet to the replacement session. Only the backend refusing the session while the refresh still owns it, or a refresh with no signed-in user, ends the session.
- A WebSocket auth or reauth refresh acts only for the socket that started it: when its task was cancelled (a disconnect cancels the proactive reauth) or a reconnect replaced the socket, its result is ignored, so it can neither close nor log out the replacement socket.
- `WebSocketManager.wsToken` is a separate token from auth — used only in `authenticate` / `reauth` WebSocket frames. It rotates independently of the session cookie.

## App lifecycle

- `SnapperApp` owns the WS lifecycle: `scenePhase` → `.active` connects, `.background` disconnects. The socket must not hold the radio while the app is suspended.
- `MainTabView` is purely a tab switcher; it does not manage the WS connection so a presented modal does not kill the socket.
- `AppDelegate` handles APNs token receipt + notification taps; everything hops to `@MainActor` immediately because `UIApplicationDelegate` itself is not main-isolated in Swift 6.

## State management

- `AppState` (`@MainActor` singleton) holds wallet selection + cached operator/wallet catalogues. Persisted to `UserDefaults` so a relaunch lands on the same wallet.
- `AppState.locale` is the user-selected country code. It persists to `UserDefaults`, drives SwiftUI `\.locale` and `\.layoutDirection` at the app root, and syncs `User.default_language` to the backend after login or a runtime picker change.
- `FinancialColorPreference` persists the user's market-color convention (`auto`, rising green, rising red). `auto` resolves from the active locale.
- Trading screens fetch fresh data on appear via `.task(id:)` modifiers keyed on the selected wallet — switching wallets re-runs the fetch automatically.

### Desk membership surface

- Settings → My desks joins the server-filtered `GET /api/operators` catalogue with `GET /api/auth/me` to mark the caller's primary desk. The client does not widen desk visibility by role; administrators see more rows only because the server authorizes and returns them.
- Every authenticated user can inspect their accessible desk labels and descriptions. The viewer-attachment form appears only when `/auth/me` includes the effective `manage:desk_memberships` permission, so capability UI remains fail-closed when the current-user request fails.
- Attachment accepts an exact viewer username and one accessible desk. Success explicitly requires the target viewer to sign out and sign in again before the new membership takes effect. Member listing and detach are intentionally outside this surface.

## Localization

- `AppLocale` is the 45-country picker surface; `CatalogLanguage` is the string-catalog language set. Most country codes map one-to-one to a translated catalog column, while `us` uses English.
- `CountryMappings` is the source of truth for catalog-language and BCP-47 locale identifiers. Tests keep it aligned with the web mapping.
- `LocaleStrings` reads `Localizable.xcstrings` directly for runtime-selected languages. `LocaleFormatters` keeps trading numbers in Western digits while preserving regional separators and date grammar.
- RTL handling is explicit: `ae`, `il`, and `ir` flip SwiftUI layout direction, and chart axis placement goes through `ChartRTLBehavior`.
- `make check-all` runs both `ios-i18n-check` and `ios-i18n-check-strict` so new view/view-model strings either route through the catalog or appear on an allowlist.

## Testing strategy

- `XCTest` for the bulk of the unit and UI suite + `Swift Testing` for the smoke target.
- `MockURLProtocol` hosts simulated REST responses; tests assert on the actual `URLRequest` shape (path, method, headers, body) rather than calling stubs that bypass the network layer.
- `FakeWebSocketTask` + `FakeWebSocketTaskFactory` stand in for `URLSessionWebSocketTask` so reconnect-race tests are deterministic.
- `FakeSleeper` (actor) replaces `Task.sleep` in tests that exercise backoff timing — verifies the manager really waits, without waiting in real time.
- `EnvelopeMinter.Provenance` is value-injectable so tests stamp predictable session/sequence ids onto outbound commands.

## Build system

- **XcodeGen** (`project.yml`) is the source of truth. The generated `Snapper.xcodeproj` is `.gitignore`'d — every contributor regenerates it locally, so signing identities and per-developer Xcode settings stay out of the tree.
- `Makefile` is the public surface (`make build`, `make test`, `make coverage`, `make archive`, `make check-all`). CI uses the build/test/coverage targets; local completion gates use `check-all`, which chains build, test, strict Swift comment scanning, and both i18n scans.
- Zero Swift Package Manager dependencies — everything runs on Apple SDK frameworks such as `Foundation`, `SwiftUI`, `Combine`, `Observation`, `UIKit`, `UserNotifications`, and `os`. Keeps the supply chain trivial to audit.

## Release pipeline

Two CI surfaces collaborate, each playing the role it is best suited for:

### GitHub Actions

- `ci.yml` (`macos-26`) — `make build && make test` on every push to `master` and every PR. Unsigned simulator build; runs in ~5-7 minutes.
- `sonarcloud.yml` (`macos-26`) — coverage scan via Xcode `xccov` → SonarCloud generic XML.
- `gitleaks.yml` (`ubuntu-latest`) — secret scan on push / PR / weekly cron.
- `i18n-screenshots.yml` (`macos-26`, manual dispatch) — opt-in screenshot
  capture modes for the 45-locale sweep, smoke/retry runs, marketing/chart
  verification; every workflow mode requires a live backend URL input. The
  mutating admin/operator/viewer Desk release UAT runs locally against a
  disposable, fingerprinted loopback fixture via `viewer-uat`.

These workflows provide build, test, coverage, and secret-scan evidence. The screenshot workflow is manually dispatched; its results are separate from the automatic push/PR checks. Branch protection is configured on GitHub rather than in these workflow files.

### Xcode Cloud (Apple-hosted)

Triggered by **tag push matching `v*`**. Used only for the release / TestFlight path. Apple's `ci_scripts/ci_post_clone.sh` hook (in this repo under `ci_scripts/`) overlays maintainer-only values from secret Workflow environment variables onto the cloned tree before `xcodegen generate`:

- `SNAPPER_DEVELOPMENT_TEAM` — Apple Developer team id used for signing
- `SNAPPER_BUNDLE_IDENTIFIER` — production bundle id registered in App Store Connect
- `SNAPPER_BACKEND_URL` — production backend the released app talks to
- `CURRENT_PROJECT_VERSION` = Apple's `CI_BUILD_NUMBER` (the starting value lives at App Store Connect → Xcode Cloud → Settings → Build Number, set once to clear the last private-monorepo TestFlight build; Xcode Cloud auto-increments from there)

`MARKETING_VERSION` (CFBundleShortVersionString) is **not** derived from the git tag. TestFlight groups builds per marketing version, so binding it to release tags would scatter testers across one group per tag. The git tag drives release narrative (CHANGELOG entry, GitHub Release page); the marketing version stays at whatever's committed in `project.yml` until the maintainer intentionally bumps it for a user-visible release.

The Workflow runs **Archive (Release)** + **TestFlight upload**, in that order. Tests are not duplicated here — GitHub Actions already gates them on push/PR, and Xcode Cloud's compute minutes are limited to 25 hours / month on the Apple Developer Program.

### Why split

- GHA on `macos-26` is free for public repos and runs the build+test gate cheaply.
- Xcode Cloud handles signing, provisioning, and TestFlight upload natively without exposing any signing identities to a third-party CI.
- Each system does what it is best at; secrets stay in the system that needs them. Forks can build locally for the simulator without any Apple Developer artefacts.
