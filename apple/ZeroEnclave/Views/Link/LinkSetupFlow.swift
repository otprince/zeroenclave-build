import SwiftUI
import ZeroEnclaveCore

#if ZE_LINK

/// Sheet flows that need the master password: turning Link on (two steps, with the choice when
/// iCloud already holds a vault) and opening the vault that replaced this one.
struct LinkSetupFlow: View {
    enum Mode { case setup, openNew }

    private enum Step { case password, ready, done, occupied, linkPassword, replaceLocal }
    private enum Choice { case adopt, replace }

    let vault: VaultService
    var mode = Mode.setup
    let onDone: () -> Void

    @Environment(LinkService.self) private var link
    @State private var step = Step.password
    /// Master password of this vault; kept until the flow ends (adopt and replace erase it).
    @State private var password = ""
    @State private var linkPassword = ""
    @State private var choice = Choice.adopt
    @State private var busy = false
    @State private var message: String?
    @State private var confirmReplaceRemote = false
    @State private var showBackup = false
    @State private var showCloud = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Group {
                switch step {
                case .password: passwordStep
                case .ready: readyStep
                case .done: doneStep
                case .occupied: occupiedStep
                case .linkPassword: linkPasswordStep
                case .replaceLocal: replaceStep
                }
            }
            .animation(.snappy, value: step)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if step != .done {
                        Button("Cancel", systemImage: "xmark", action: onDone).disabled(busy)
                    }
                }
            }
        }
        .interactiveDismissDisabled(busy || step == .done)
        .onDisappear {
            password = ""
            linkPassword = ""
        }
        .sheet(isPresented: $showBackup) {
            NavigationStack {
                BackupSettingsView(vault: vault)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { showBackup = false } }
                    }
            }
            .privacyCover()
        }
        .sheet(isPresented: $showCloud) {
            NavigationStack {
                LinkCloudSeesView(vault: vault)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { showCloud = false } }
                    }
            }
        }
        .confirmSheet(
            isPresented: $confirmReplaceRemote, systemImage: "exclamationmark.triangle.fill",
            title: "Replace the vault in iCloud",
            message: "The vault in iCloud is deleted. Other devices keep their copy.",
            actions: [ConfirmAction(title: "Replace", role: .destructive) { enable(replace: true) }])
    }

    // MARK: Steps

    private var passwordStep: some View {
        page(
            FlowHeader(
                icon: "arrow.triangle.2.circlepath", step: mode == .setup ? Text("Step 1 of 2") : nil,
                title: Text("Confirm with master password"), subtitle: message ?? "", isError: message != nil)
        ) {
            PasswordInput(title: "Master password", text: $password, onSubmit: verify, focus: $focused)
            primaryButton("Continue", disabled: password.isEmpty, action: verify)
        }
        .autoFocus($focused)
    }

    private var readyStep: some View {
        page(
            FlowHeader(
                icon: "lock.icloud.fill", step: Text("Step 2 of 2"), title: Text("Ready to upload"),
                subtitle: message ?? "",
                isError: message != nil)
        ) {
            VStack(alignment: .leading, spacing: 20) {
                point("lock.shield.fill", "Encrypted before upload", "iCloud receives the same encrypted files as this device.")
                point("iphone.gen3", "Continues in the background", "iCloud finishes uploading, even when the app is closed.")
            }
            primaryButton("Turn on Enclave Link", disabled: false) { enable(replace: false) }
            Button("What the cloud sees") { showCloud = true }
                .font(.subheadline)
                .disabled(busy)
        }
    }

    private var doneStep: some View {
        page(
            FlowHeader(
                icon: "checkmark.circle.fill", title: Text("Enclave Link is on"),
                subtitle: String(localized: "The vault now syncs with iCloud."))
        ) {
            primaryButton("Done", disabled: false, action: onDone)
        }
    }

    private var occupiedStep: some View {
        page(
            FlowHeader(
                icon: "icloud.fill", title: Text("There is already a vault in iCloud"),
                subtitle: message ?? "", isError: message != nil)
        ) {
            VStack(spacing: 10) {
                choiceRow(
                    .adopt, "Add its contents", "Photos, videos, documents and albums move into the vault in iCloud.")
                choiceRow(.replace, "Replace this vault", "The vault on this device is deleted.")
            }
            Text("Inner Enclaves on this device are deleted in both cases.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            primaryButton("Continue", disabled: false) {
                message = nil
                step = choice == .adopt ? .linkPassword : .replaceLocal
            }
            VStack(spacing: 4) {
                Button("Replace the vault in iCloud", role: .destructive) { confirmReplaceRemote = true }
                Text("The vault in iCloud is deleted. Other devices keep their copy.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .disabled(busy)
        }
    }

    private var linkPasswordStep: some View {
        page(
            FlowHeader(
                icon: "icloud.fill", title: Text("Add its contents"),
                subtitle: message ?? String(localized: "Enter the master password of the vault in iCloud."),
                isError: message != nil)
        ) {
            PasswordInput(title: "Master password", text: $linkPassword, onSubmit: adopt, focus: $focused)
                .disabled(busy)
            if let progress = link.adoptProgress {
                ProgressView(value: progress)
                    .accessibilityLabel("Add its contents")
                    .accessibilityValue(Text(progress, format: .percent.precision(.fractionLength(0))))
            }
            primaryButton("Add its contents", disabled: linkPassword.isEmpty, action: adopt)
        }
        .autoFocus($focused)
    }

    private var replaceStep: some View {
        page(
            FlowHeader(
                icon: "exclamationmark.triangle.fill", title: Text("Replace this vault"),
                subtitle: message ?? String(localized: "The vault on this device is deleted."),
                isError: message != nil)
        ) {
            Button { showBackup = true } label: {
                Text("Create backup first").frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .disabled(busy)
            Button(role: .destructive, action: replaceLocal) {
                Group {
                    if busy { ProgressView() } else { Text("Replace this vault") }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .foregroundStyle(Theme.onAccent)
            .tint(.red)
            .controlSize(.large)
            .disabled(busy)
            Text("Inner Enclaves on this device are deleted in both cases.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Pieces

    private func page<Header: View, Content: View>(
        _ header: Header, @ViewBuilder content: () -> Content
    ) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                header
                VStack(spacing: 16) { content() }
                    .padding(.horizontal, 24)
                    .padding(.top, 24)
            }
            .padding(.vertical, 24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
    }

    private func primaryButton(_ title: LocalizedStringKey, disabled: Bool, action: @escaping () -> Void)
        -> some View
    {
        Button(action: action) {
            Group {
                if busy { ProgressView() } else { Text(title) }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .foregroundStyle(Theme.onAccent)
        .controlSize(.large)
        .disabled(disabled || busy)
    }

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

    private func choiceRow(_ value: Choice, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        let isSelected = choice == value
        return Button { choice = value } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Theme.mint : .secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity)
            .background(.background.secondary, in: .rect(cornerRadius: 16))
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(
                        isSelected ? AnyShapeStyle(Theme.mint) : AnyShapeStyle(.separator.opacity(0.6)),
                        lineWidth: isSelected ? 2 : 0.5)
            }
            .contentShape(.rect(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: Actions

    private static func text(for error: Error) -> String {
        (error as? VaultFailure)?.message ?? VaultService.message(for: error)
    }

    /// Checks the master password of this vault, then moves on.
    private func verify() {
        guard !password.isEmpty, !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            guard await vault.verifyPassword(password) else {
                password = ""
                message = String(localized: "Wrong master password.")
                focused = true
                return
            }
            focused = false
            step = mode == .setup ? .ready : .replaceLocal
        }
    }

    private func enable(replace: Bool) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                try await link.enable(replace: replace)
                step = .done
            } catch ZeError.RemoteOccupied {
                step = .occupied
            } catch {
                message = Self.text(for: error)
            }
        }
    }

    /// "Add its contents": on success the vault service shows the lock screen and this sheet goes with it.
    private func adopt() {
        guard !linkPassword.isEmpty, !busy else { return }
        busy = true
        message = nil
        let (local, remote) = (password, linkPassword)
        linkPassword = ""
        Task {
            defer { busy = false }
            do {
                try await link.adopt(localPassword: local, linkPassword: remote)
            } catch {
                message = Self.text(for: error)
                focused = true
            }
        }
    }

    private func replaceLocal() {
        guard !busy else { return }
        busy = true
        message = nil
        let value = password
        Task {
            defer { busy = false }
            do {
                try await link.replaceLocal(password: value)
            } catch {
                message = Self.text(for: error)
            }
        }
    }
}

#endif
