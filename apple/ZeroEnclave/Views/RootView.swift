import SwiftUI
import UIKit

struct RootView: View {
    let vault: VaultService
    @Environment(\.scenePhase) private var scenePhase
    /// The Files picker lives here, not in `UnlockedView`: a lock while the picker is open must
    /// not tear its presentation down, or the picker keeps a dead "Open" button on screen.
    @State private var fileImports = FileImportQueue()
    #if ZE_LINK
        @Environment(LinkService.self) private var link
    #endif

    var body: some View {
        ZStack {
            Theme.canvas.ignoresSafeArea()
            content
        }
        .onChange(of: fileImports.isPresenting) { _, presenting in
            guard presenting else { return }
            // Browsing Files counts as activity: the user is working in the app, not away from it.
            vault.noteActivity()
            DocumentPickerHost.shared.present(
                contentTypes: fileImports.pickerTypes,
                onPicked: { fileImports.receive($0) },
                onCancel: { fileImports.cancel() })
        }
        // Files → share → Private Vault: a second way in that does not touch the picker at all.
        .onOpenURL { url in fileImports.receiveExternal([url]) }
        .privacyCover(isEnabled: vault.state.needsPrivacyCover)
        .tint(Theme.mint)
        .onChange(of: scenePhase) { _, phase in
            // The picker shows file names: it must not sit above the lock screen or end up in a
            // snapshot of the app switcher.
            if phase != .active { DocumentPickerHost.shared.dismiss() }
            if phase == .background { vault.lockIfNeeded() }
            #if ZE_LINK
                // Passes run while the app is open, one more after it closes; iCloud finishes
                // uploads on its own.
                if phase == .active { link.start() } else if phase == .background { link.finishInBackground() }
            #endif
        }
        #if ZE_LINK
            .onChange(of: vault.isUnlocked) { _, unlocked in
                if !unlocked { link.vaultLocked() }
                link.trigger()
            }
            .task { link.start() }
        #endif
        .onReceive(
            NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
        ) { _ in
            vault.lockIfNeeded()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch vault.state {
        case .noVault:
            WelcomeView(vault: vault)
        case .onboarding:
            OnboardingView(vault: vault)
        case .recoveryKeyReview:
            RecoveryKeyView(recoveryKey: vault.pendingRecoveryKey ?? "") {
                vault.acknowledgeRecoveryKey()
                vault.finishOnboarding()
            }
        case .locked:
            UnlockView(vault: vault)
        case .unlocked:
            UnlockedView(vault: vault, fileImports: fileImports)
                .onAnyTouch { vault.noteActivity() }
        }
    }
}
