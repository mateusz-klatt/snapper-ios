# Architecture: MVVM seams in snapper-ios

Adopted in v0.3.1 as a coverage-driven refactor. The View / VM
split, mocking strategy, and concurrency rules are captured below;
each release-critical file lands its own PR following the same
shape.

## The split

Most release-critical Views have a paired `@MainActor @Observable`
ViewModel. The View owns layout + transient presentation flags;
the VM owns load / submit / error / business state. Small one-off
surfaces may still call services directly when there is no reusable
state or decision logic to extract.

| Concern | Owner | Example |
|---|---|---|
| Layout / SwiftUI body | View | `Form { Section { ... } }` |
| Sheet / alert booleans | View `@State` | `pendingCancelOrder`, `pendingClosePosition` |
| New-order presentation identity | VM | `OrdersViewModel.NewOrderPresentation` |
| Form `FocusState`, navigation | View `@State` | `@FocusState private var field` |
| Form-binding scaffolding (`Binding<Bool>` adapters for sheets) | View | `Binding(get: { ... != nil }, set: { ... })` |
| Data arrays | VM | `var positions: [PositionSnapshot]` |
| Loading + error state | VM | `var isLoading: Bool`, `var loadError: APIError?` |
| Submit / mutation errors | VM | `var submitError: String?` |
| Async load / submit methods | VM | `func load() async`, `func submitMarketReduce(...) async -> Bool` |
| Filtered / derived getters | VM | `var filteredOpen: [OrderStatus]` |

New-order presentation is a narrow exception to View-owned presentation flags.
The VM freezes a fresh UUID and the selected wallet and venues before showing
the sheet. Submission, reload publication and dismissal require that original
UUID to remain active. Cancel, interactive dismissal and disappearance end only
their captured presentation UUID, so an old completion cannot affect a newer
sheet. The View uses the item UUID as its identity to create a fresh form VM.

## ViewModel contract

```swift
@MainActor
@Observable
final class XxxViewModel {

    var data: [Item] = []
    var isLoading = false
    var loadError: APIError?
    var submitError: String?

    private let api: APIClientProtocol
    private let appState: AppState

    init(api: APIClientProtocol = APIClient.shared, appState: AppState = AppState.shared) {
        self.api = api
        self.appState = appState
    }

    func load() async { ... }
    func submit(...) async -> Bool { ... }
}
```

## Service mocking strategy

| Surface | Mock pattern |
|---|---|
| ViewModel tests | Inject `MockAPIClient` — closure-overridable class conforming to `APIClientProtocol`. Lock-protected handler slots so concurrent VM calls (`async let` fan-out) don't race. Default behavior: throw `APIError.invalidResponse` so unconfigured calls fail loudly. |
| Service-stack tests (`APIClientNetworkTests` etc.) | Keep `URLProtocol` interception against the concrete `APIClient` to verify JSON encode / decode contract end-to-end. |
| Auth seam | `AuthRefreshing` protocol (older seam in `Services/Protocols.swift`); `AuthService` is the production conformer. |

## Concurrency rules

- ViewModels are `@MainActor` at the class level. All public methods
  run on the main actor; all stored state is main-actor-isolated.
- `async let` parallel fan-out (e.g. `OrdersViewModel.load()` doing
  orders + executions concurrently) composes cleanly under
  class-level `@MainActor` — the actor suspends during I/O, it
  doesn't serialize concurrent network calls.
- `APIClientProtocol` is `Sendable` so closure-based mocks can cross
  isolation boundaries during concurrency tests.

## Coverage philosophy

The v0.3.1 MVVM extraction remains the coverage strategy:

1. **Step 1 (Strategy C)** — push load / submit / filter / decision
   logic into VMs (DONE in v0.3.1: NewOrderSheet / WalletPicker /
   AttachBracket / AttachTrailing / OrdersView / PositionsView /
   NotificationPrefsView all extracted; ViewModels directory
   reaches 97% line coverage).
2. **Step 2 (full-source reporting)** — SonarCloud consumes the generic
   Xcode coverage report without source or coverage exclusions. SwiftUI
   views, app lifecycle wiring, and generated models remain visible in the
   project-wide denominator and issue analysis; `SnapperTests` and
   `SnapperUITests` remain test code through `sonar.tests`, not excluded
   source trees.

The historical v0.3.1 metric after exclusions was **83.8%**
(1746/2083 production-logic lines). It is no longer comparable to the
full-source project metric. Its layered breakdown remains useful as a
diagnostic baseline:

| Layer | Coverage |
|---|---|
| ViewModels (`Snapper/ViewModels/`) | 97.0% |
| Services (`Snapper/Services/`) | 75.8% |
| Config (`Snapper/Config/`) | 68.0% |
| Models (`Snapper/Models/`, non-generated) | 54.5% |

We deliberately do **not** adopt ViewInspector or snapshot testing — both
were rejected at the v0.3.0 architect consensus and the rejection was
reaffirmed for v0.3.1. ViewInspector is fragile to SwiftUI internal changes
and snapshot testing inflates coverage without exercising real branches.
VMs and services continue to bear the testable load, while the aggregate
Sonar metric now reports unexecuted declarative chrome instead of hiding it.

## When to extract a ViewModel vs not

**Extract** when the View owns:
- Async load / submit methods (`private func load() async`).
- Mutation-result error state (`submitError`, `loadError`).
- Derived collections (filtered / sorted / capped lists).
- Form validation + body building (`canSubmit`, `buildBody`).

**Skip** when the View is:
- Pure layout chrome over a parent-injected closure.
- A single-purpose row / card type (`PositionCard`, `OrderRow`).
- A wrapper around already-VM-owned state.

## Idempotency keys

Sheets that mint an idempotency key for retry-safe submission
(`NewOrderSheet`, `ReducePositionView`, `AttachBracketSheet`,
`AttachTrailingStopSheet`) preserve the key across retries of the same
effective request:

- VM init (or sheet init) mints the key once.
- Retry of an unchanged request within the same sheet reuses the key (backend dedup).
- `NewOrderSheet` and `ReducePositionView` rotate their key for a material payload correction, while equivalent parsed numbers or an unchanged quantity retain it.
- Sheet dismissal + re-open mints a fresh key (new presentation).

Tests must verify the key is stable across unchanged retries, material
payload corrections rotate it, and new presentations receive a fresh key.
The presentation UUID is independent of this backend idempotency key.

### Orders and position reductions survive a relaunch

Every `POST /api/orders` intent — both new orders and position reduce/close
orders — outlives its sheet or alert and the process. There is no unpersisted
order-create endpoint on `APIClient`; all order creates flow through
`OrderSubmitter`, a process-wide `@MainActor` state machine over
`PendingOrderStore`, sharing one durable slot per `(backend, identity)`
namespace:

- **Freeze, then send.** For new orders, Review freezes the body, mints the
  envelope and encodes the wire bytes once, and captures the session (backend,
  user, desk, delegate, wallet and permissions); Confirm sits at the bottom of
  the form, away from the toolbar's Review button, arms 600 ms after the
  review appears, carries the review's token, and spends it on first tap. For
  position close and partial reduce, confirming the close alert or tapping
  Submit reduction in `ReducePositionView` freezes the reduce-only market
  command and its wire bytes once with a body-carried `idempotency_key` and
  captures the same session snapshot. In both flows, the wallet counts only
  when the selection is the backend session's active wallet and one of the
  loaded wallets (and, for a position, matches `position.walletPublicId`);
  otherwise nothing can start and any existing record stays parked. The shell
  loads the wallets and scopes the backend session as soon as a session is
  established, whatever tab opens first.
- **Write-ahead.** Send claims the namespace and persists the record
  (`reserveIfEmpty`, a durable write). It then re-reads the session and
  sends the stored bytes via `APIClient.createOrder(_:pin:)`.
  `AuthService.createContext` builds the request (and the 401 replay) only
  while the signed-in user still holds the record's scope: the same active
  wallet, desk, delegate and permissions. A refresh that changed any of them
  sends nothing. If the write fails, nothing is sent, and a failed full sync is
  reported as a storage error. A Retry first rewrites the record durably
  (`rearm`). The work runs in a task the submitter owns, so dismissing a sheet
  or unmounting a tab never cancels it.
- **Settle** always runs, using the namespace and key the send token
  captured. A created order or a first-attempt refusal deletes the
  record. An unknown outcome or a 409 (`idempotency_key_reused` or bare)
  rewrites it. A first attempt that sent nothing because the session changed
  stays parked under its own namespace. A settle that can't be stored is
  remembered in memory, and only "Clear local record" is offered for it.
- **Recovery and the gate.** `MainTabView` reads the slot of the
  signed-in backend and user whenever either changes. An unresolved
  order (whether from New Order, Reduce or Close) shows
  `UnresolvedOrderBanner` above every tab, whatever the Orders permissions. The
  banner offers Check Orders, Retry (only in the exact scope the order was
  captured in) and Dismiss (after a warning that the order may have been
  placed). Check Orders scopes the Orders list to the order's own wallet, with
  a notice and a button back to the selected wallet. The scope ends when that
  order is created or refused, on a durable Dismiss or a wallet pick, and is
  ignored while nothing is unresolved. A Retry that creates the order bumps
  `statusCheckRequests`, reloading both Orders and Positions. Dismiss clears
  only once the slot is durably empty (the unlink and a synced `orders/`
  directory); otherwise the gate stays closed and the banner says the record
  could not be cleared. A created new order closes its sheet at once, before
  the list reloads; an unknown, 409, parked or stuck outcome closes
  `NewOrderSheet` or `ReducePositionView` and hands over to the banner. While a
  record, an unreadable slot, a remembered outcome or a send exists, the `+`
  button and Review on Orders and the Reduce and Close actions on Positions are
  refused. While a send runs, the shell takes no taps. Logout warns but is
  never blocked; the record reappears on the next sign-in to the same backend
  and account.
- **UI after an await.** Callers publish a result only while the sheet's
  presentation (when applicable) and the session's namespace are still the ones
  the order was initiated in.

## Backend URL override (v0.4.0)

`BackendURLStore` is the single source of truth for the active
backend base URL. It is **not** a ViewModel — it sits one layer
below `AppConfig` and is consumed via:

- `AppConfig.baseURL` (sync, called from the URL providers in
  `APIClient` / `AuthService` / `WebSocketManager`). `APIClient`
  uses a `@Sendable` provider closure; the `AuthService` and
  `WebSocketManager` providers are `@MainActor`-bound. All three
  need a synchronous read path so override resolution never
  suspends mid-request.
- `BackendURLStore.shared.currentEffectiveURL()` for code paths
  that need the resolved `URL` directly.

The store is a `final class @unchecked Sendable` whose mutable
state lives behind `OSAllocatedUnfairLock`. The lock pattern is
deliberate: if it were an `actor`, sync `@Sendable` reads from
`apiBaseURLProvider` would force every URL evaluation through an
`await`, which the existing service architecture doesn't support
without invasive refactoring. The lock keeps reads cheap and
synchronous while still satisfying Swift 6 strict concurrency.

The editor surface lives in two places:

- `LoginView` — collapsed `DisclosureGroup("Advanced (custom
  backend)")`. Save → `saveOverride` directly. No logout (user is
  unauthenticated).
- `SettingsView` — `Change backend…` button → confirm alert →
  `BackendURLEditor` sheet → on Save: sequenced sign-out
  documented in `CHANGELOG.md` v0.4.0 entry. The sequence is
  intentionally simple ("best-effort logout + force relogin")
  rather than a smooth in-session switch; that richer flow remains
  out of current scope pending real-user signal.

Validation rules in `BackendURLStore.canonicalize` are the single
authority on what is acceptable input; the editor surfaces user-
facing copy that mirrors them. **Do not** add bypass paths that
let unsanitized URLs reach the store — every persisted override
is revalidated against current policy on every load, so a release
build will silently clear an entry that was acceptable in DEBUG
but not in Release (e.g. `http://localhost`).
