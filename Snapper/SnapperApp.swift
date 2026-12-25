import SwiftUI

@main
struct SnapperApp: App {

    /// Reset persisted session state when the screenshot harness
    /// passes ``-snapper.resetSessionState YES`` at launch. Runs in
    /// the App struct's ``init()`` so the clear lands before
    /// ``WindowGroup``'s content closure evaluates and triggers the
    /// first authenticated API call — at that point
    /// ``URLSession.shared`` would otherwise attach the persisted
    /// cookies from ``HTTPCookieStorage.shared`` and the test runner
    /// would see a logged-in screen instead of ``LoginView``. The
    /// AppDelegate copy of this helper is kept as defense in depth.
    /// DEBUG-only so production launches cannot be tricked into
    /// clearing the session by a hostile launch argument.
    init() {
        #if DEBUG
        Self.resetSessionStateIfRequested()
        #endif
    }

    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var authService = AuthService.shared
    @StateObject private var webSocketManager = WebSocketManager.shared
    @StateObject private var notificationService = NotificationService.shared
    @StateObject private var navigationCoordinator = NavigationCoordinator.shared
    @Environment(\.scenePhase) private var scenePhase

    /// Inline implementation mirrors the one in ``AppDelegate``.
    /// Side-effects are explicitly scoped to ``HTTPCookieStorage.shared``
    /// cookies + ``selected_wallet_public_id`` / ``snapper.devAutoLoginUser``
    /// / ``snapper.devAutoLoginPass`` UserDefaults keys. The locale
    /// picker, financial-color preference, and backend URL override
    /// survive — the harness sets the backend URL via a separate
    /// ``-snapper.customBackendURL`` launch argument.
    #if DEBUG
    private static func resetSessionStateIfRequested() {
        let defaults = UserDefaults.standard
        let requested = defaults.bool(forKey: "snapper.resetSessionState")
            || defaults.string(forKey: "snapper.resetSessionState") == "YES"
        guard requested else { return }
        for cookie in HTTPCookieStorage.shared.cookies ?? [] {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
        defaults.removeObject(forKey: "selected_wallet_public_id")
        defaults.removeObject(forKey: "snapper.devAutoLoginUser")
        defaults.removeObject(forKey: "snapper.devAutoLoginPass")
    }
    #endif

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(authService)
                .environmentObject(webSocketManager)
                .environmentObject(notificationService)
                .environmentObject(navigationCoordinator)
                .environment(AppState.shared)
                .tint(.brandGreen)
                .onChange(of: scenePhase) { _, newPhase in
                    handleScenePhase(newPhase)
                }
                .onChange(of: authService.canUseAuthenticatedFeatures) { _, isAuth in
                    handleAuthChange(isAuth)
                }
        }
    }

    /// Connect on foreground / disconnect on background. Matches the
    /// iOS lifecycle: the socket must not hold the radio while the
    /// app is suspended.
    ///
    /// On `.active` we also re-poll notification authorization so an
    /// already-authorized + logged-in user gets a fresh APNs token
    /// delivered through `AppDelegate` (the system only fires
    /// `didRegisterForRemoteNotifications…` in response to a fresh
    /// `registerForRemoteNotifications()` call — without this hook a
    /// cold-relaunch leaves `DeviceRegistrationService` stuck in
    /// `.awaitingToken` forever).
    private func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            if authService.canUseAuthenticatedFeatures {
                webSocketManager.connect()
                Task { await notificationService.refreshAuthorizationStatus() }
            }
        case .background:
            webSocketManager.disconnect()
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    /// Login flips `isAuthenticated` to true while the app is already
    /// `.active` — scenePhase doesn't fire, so we need a second
    /// observer to kick the WS connect AND the durable APNs
    /// re-registration. Without the registration call here, a user
    /// who logs out and logs back in without ever backgrounding the
    /// app stays stuck in `.awaitingToken` until the next
    /// background→active cycle. Logout is the mirror case;
    /// `disconnect()` is idempotent so the compound "logout +
    /// background" path is safe. A role refresh also re-evaluates this
    /// lifecycle gate, disconnecting streams for unrecognized identities.
    private func handleAuthChange(_ isAuth: Bool) {
        if isAuth {
            webSocketManager.connect()
            Task { await notificationService.refreshAuthorizationStatus() }
        } else {
            webSocketManager.disconnect()
        }
    }
}

/// Root view that owns the SwiftUI environment locale + layout-
/// direction wiring. Pulled out of ``SnapperApp/body`` because
/// reading ``AppState.shared.locale`` inline inside the
/// ``WindowGroup`` content closure did not reliably re-evaluate
/// when ``locale`` mutated: SwiftUI's ``@Observable`` tracking
/// registers reads from ``View.body``, not from ``App.body``'s
/// scene closure, so locale-driven environment values were
/// pinned at app launch. The pin manifested as ``Text(LocalizedStringKey)``
/// resolving against the launch language regardless of the user's
/// picker selection, and as ``\.layoutDirection`` staying RTL/LTR
/// from the initial locale even after switching to a code with
/// the opposite directionality.
///
/// Reading ``appState.locale`` through ``@Environment(AppState.self)``
/// here puts the read inside a tracked ``View.body``; SwiftUI then
/// re-evaluates ``RootView/body`` on every locale change and
/// re-emits the environment modifiers with fresh values, which
/// propagate to every descendant.
struct RootView: View {
    @Environment(AppState.self) private var appState
    @EnvironmentObject private var authService: AuthService
    /// False until the cold-start ``AuthService/restoreSession()``
    /// attempt has finished or ``SessionRestoreGate/deadline`` has
    /// passed, so a returning user sees a neutral placeholder instead
    /// of a flash of ``LoginView``. It never flips back, so a later
    /// logout always lands on ``LoginView``.
    @State private var sessionRestoreFinished = false

    /// True when this process is the host app for the unit-test bundle.
    /// The cold-start restore is skipped there so running the unit tests
    /// never sends the simulator's persisted refresh cookie to a real
    /// backend or flips ``AuthService.shared`` underneath a test. UI
    /// tests launch the app without this variable and still restore.
    private static var isUnitTestHost: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    /// Which top-level screen ``RootView`` shows.
    enum Route: Equatable {
        case main
        case restoring
        case login

        /// An authenticated session always wins, so a restore that
        /// succeeds after the placeholder deadline still lands on the
        /// signed-in screens; otherwise the placeholder shows only
        /// until the restore gate has finished.
        static func resolve(isAuthenticated: Bool, restoreFinished: Bool) -> Route {
            if isAuthenticated {
                return .main
            }
            return restoreFinished ? .login : .restoring
        }
    }

    var body: some View {
        Group {
            switch Route.resolve(isAuthenticated: authService.isAuthenticated, restoreFinished: sessionRestoreFinished) {
            case .main:
                /// Force re-mount of the authenticated tab tree on
                /// locale change. ``.environment(\.locale, ...)`` +
                /// ``\.layoutDirection`` alone are not enough:
                /// SwiftUI's ``NavigationStack`` caches its layout
                /// direction internally on first mount, so a switch
                /// from an RTL locale (``ae`` / ``il`` / ``ir``) to
                /// an LTR locale leaves the Settings / Alerts /
                /// Orders / Positions stacks rendering
                /// right-to-left with the new language's text —
                /// the visually broken state the user flagged after
                /// toggling Israel → United States in Settings.
                ///
                /// Re-mounting via ``.id(appState.locale)`` discards
                /// the cached stacks and rebuilds them under the
                /// freshly-emitted environment values.
                ///
                /// Scoped to the authenticated branch (NOT the
                /// outer ``Group``) so a locale change from
                /// ``LoginView``'s own ``LocaleSwitcher`` chip does
                /// not re-mount the login form and discard the
                /// user's in-progress username/password ``@State``.
                if authService.canUseAuthenticatedFeatures {
                    MainTabView()
                        .id(appState.locale)
                } else {
                    UnrecognizedRoleView()
                }
            case .restoring:
                ZStack {
                    Color.bgBase
                        .ignoresSafeArea()
                    ProgressView()
                }
                .accessibilityIdentifier("session.restoring")
            case .login:
                LoginView()
            }
        }
        .task {
            if !Self.isUnitTestHost {
                let authService = authService
                let restore = Task { await authService.restoreSession() }
                await SessionRestoreGate.wait(for: restore)
            }
            sessionRestoreFinished = true
        }
        .environment(\.locale, LocaleEnvironmentResolver.environmentLocale(for: appState.locale))
        .environment(\.layoutDirection, LocaleEnvironmentResolver.layoutDirection(for: appState.locale))
    }
}

/// Fail-closed landing screen shown when a signed-in user carries a role
/// this app build does not recognize yet. Uses existing catalog keys so
/// all 45 locales render without introducing untranslated copy.
private struct UnrecognizedRoleView: View {
    @Environment(AppState.self) private var appState
    @EnvironmentObject private var authService: AuthService

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "person.badge.shield.exclamationmark")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(LocalizedStringKey("common.unknown"))
                .font(.title2.bold())
            Text(
                verbatim: String(
                    format: LocaleStrings.localized(
                        "settings.account.role",
                        in: appState.locale.catalogLanguage
                    ),
                    authService.currentUser?.role.rawValue ?? ""
                )
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            Button(role: .destructive) {
                Task { await authService.logout() }
            } label: {
                Text(LocalizedStringKey("settings.logout.button"))
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 8)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.bgBase)
        .accessibilityIdentifier("auth.unrecognizedRole")
    }
}
