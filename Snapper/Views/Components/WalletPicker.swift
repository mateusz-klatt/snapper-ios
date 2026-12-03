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
/// Paper wallets are tagged ``(paper)`` after the label so the user
/// cannot confuse a paper-mode session with a live one — backend
/// disambiguation is ``(label, is_paper)``-keyed and the UI mirrors
/// that exactly.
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
                        Task { await viewModel.loadWallets() }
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
            let previousPublicId = viewModel?.selectedWalletPublicId
            await viewModel?.loadWallets()
            if let publicId = viewModel?.selectedWalletPublicId,
               viewModel?.availableWallets.contains(where: { $0.publicId == publicId }) == true {
                let didSelect = await authService.selectActiveWallet(publicId)
                if !didSelect {
                    let validPrevious = previousPublicId.flatMap { previous in
                        (viewModel?.availableWallets.contains(where: { $0.publicId == previous }) == true)
                            ? previous
                            : nil
                    }
                    viewModel?.selectWallet(
                        viewModel?.selectedWalletPublicId == nil ? nil : validPrevious
                    )
                }
            }
        }
    }
}
