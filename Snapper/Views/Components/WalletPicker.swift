import SwiftUI

/// Compact wallet selector surfaced in the Home tab toolbar.
///
/// Refactored to MVVM in v0.3.1 — the View is a thin Menu binder
/// over `WalletPickerViewModel`. Async `loadWallets()`, error
/// state, and the AppState writes for selection / availability all
/// live in the VM.
///
/// Reads + writes `AppState.selectedWalletPublicId` via the VM so
/// other tabs (Positions, Orders) can filter to the wallet the user
/// picked here. Loads wallets on first appearance via
/// `APIClient.fetchWallets`; on success, falls through to the first
/// wallet when the user has not yet picked one (first-launch UX).
///
/// Every wallet renders as ``<label> · <Mode>`` (for example
/// "paper · Paper") so the user cannot confuse a paper-mode session
/// with a live one — backend disambiguation is
/// ``(label, is_paper)``-keyed and the UI mirrors that exactly.
struct WalletPicker: View {

    @Environment(AppState.self) private var appState
    @EnvironmentObject private var authService: AuthService
    @State private var viewModel: WalletPickerViewModel?

    var body: some View {
        Menu {
            if let viewModel {
                if viewModel.shouldShowLoadError, let loadError = viewModel.loadError {
                    Text(LocalizedStringKey("wallet.error.loadFailed"))
                    Text(loadError.localizedDescription)
                    Button(LocalizedStringKey("common.retry")) {
                        Task { await Self.refreshWallets(viewModel: viewModel, scoper: authService) }
                    }
                } else if viewModel.availableWallets.isEmpty && !viewModel.isLoading {
                    Text(LocalizedStringKey("wallet.picker.unavailable"))
                } else {
                    ForEach(viewModel.availableWallets, id: \.publicId) { wallet in
                        Button {
                            Task {
                                if await authService.selectActiveWallet(wallet.publicId) {
                                    viewModel.selectWallet(wallet.publicId)
                                }
                            }
                        } label: {
                            HStack {
                                Text(verbatim: WalletPickerViewModel.walletDisplayName(
                                    wallet,
                                    language: appState.locale.catalogLanguage
                                ))
                                if wallet.publicId == viewModel.selectedWalletPublicId {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: (viewModel?.shouldShowLoadError ?? false)
                    ? "exclamationmark.triangle"
                    : "wallet.bifold")
                if let label = viewModel?.currentLabel {
                    Text(verbatim: label)
                } else {
                    Text(LocalizedStringKey("wallet.picker.loading"))
                }
                Image(systemName: "chevron.down")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(.systemGray6))
            .clipShape(Capsule())
        }
        .accessibilityIdentifier("wallet.picker")
        .task {
            if viewModel == nil {
                viewModel = WalletPickerViewModel(api: appState.apiClient, appState: appState)
            }
            if let viewModel {
                await Self.refreshWallets(viewModel: viewModel, scoper: authService)
            }
        }
    }

    /// The one load-and-scope entry point that appearance and Retry
    /// both use, so the two paths cannot drift apart again.
    static func refreshWallets(
        viewModel: WalletPickerViewModel,
        scoper: WalletScopeSelecting
    ) async {
        await viewModel.loadAndScope(using: scoper)
    }
}
