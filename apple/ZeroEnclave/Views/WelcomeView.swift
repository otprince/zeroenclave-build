import SwiftUI

struct WelcomeView: View {
    let vault: VaultService

    @State private var showImporter = false
    @State private var importURL: URL?
    #if ZE_LINK
        @Environment(LinkService.self) private var link
        @Environment(LinkPurchases.self) private var linkPurchases
        @State private var showPlans = false
        @State private var linkBusy = false
        @State private var linkMessage: String?
    #endif

    var body: some View {
        // Scrolls only when the content does not fit (small screens, large text sizes).
        GeometryReader { proxy in
            ScrollView {
                content.frame(minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        #if ZE_LINK
        .task { await link.checkRemote() }
        .sheet(isPresented: $showPlans) {
            LinkPlanPicker { openWithLink() }
        }
        #endif
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.zeroEnclaveBackup, .data]) {
            if case .success(let url) = $0 { importURL = url }
        }
        .sheet(isPresented: Binding(get: { importURL != nil }, set: { if !$0 { importURL = nil } })) {
            if let importURL {
                BackupImportView(vault: vault, url: importURL, mode: .restore) { self.importURL = nil }
                    .privacyCover()
            }
        }
    }

    private var content: some View {
        VStack(spacing: 32) {
            Spacer()
            AppMark()
            VStack(spacing: 8) {
                Text("Private Vault")
                    .font(.largeTitle.weight(.bold))
                Text("A private vault for your photos, videos and documents.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                // The claim stays English in every language.
                Text(verbatim: "Private by design.")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.mint)
            }
            VStack(alignment: .leading, spacing: 20) {
                point("iphone", "On your device", "Your vault stays on your device. Sync with Enclave Link is optional and encrypted.")
                point("key.fill", "Zero Knowledge", "Keys are created and stored only on your device. Without your password, the data cannot be read.")
                point("chevron.left.forwardslash.chevron.right", "Open Source", "Source code under GPLv3, open for review.")
            }
            Spacer()
            #if ZE_LINK
                if link.remoteHasVault == true {
                    // A vault in iCloud comes first, so nobody starts a second one by mistake.
                    VStack(spacing: 12) {
                        Label("There is a vault in iCloud.", systemImage: "lock.icloud.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        openWithLinkButton
                        if let linkMessage { Notice(verbatim: linkMessage) }
                        getStartedButton(prominent: false)
                    }
                } else {
                    getStartedButton(prominent: true)
                }
            #else
                getStartedButton(prominent: true)
            #endif
            Button {
                showImporter = true
            } label: {
                Text("Restore from backup").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
        .padding(24)
    }

    @ViewBuilder
    private func getStartedButton(prominent: Bool) -> some View {
        let button = Button {
            vault.beginOnboarding()
        } label: {
            Text("Get started").frame(maxWidth: .infinity)
        }
        .controlSize(.large)
        if prominent {
            button.buttonStyle(.glassProminent).foregroundStyle(Theme.onAccent)
        } else {
            button.buttonStyle(.glass)
        }
    }

    #if ZE_LINK
    private var openWithLinkButton: some View {
        Button {
            if linkPurchases.hasLink { openWithLink() } else { showPlans = true }
        } label: {
            Group {
                if linkBusy {
                    ProgressView()
                } else {
                    Label("Open with Enclave Link", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .foregroundStyle(Theme.onAccent)
        .controlSize(.large)
        .disabled(linkBusy)
    }

    /// Takes the header from iCloud; the lock screen then asks for the master password.
    private func openWithLink() {
        guard !linkBusy else { return }
        linkBusy = true
        linkMessage = nil
        Task {
            defer { linkBusy = false }
            do {
                try await link.join()
                vault.vaultAppeared()
            } catch {
                linkMessage = VaultService.message(for: error)
            }
        }
    }
    #endif

    private func point(_ symbol: String, _ title: LocalizedStringKey, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(Theme.mint)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
