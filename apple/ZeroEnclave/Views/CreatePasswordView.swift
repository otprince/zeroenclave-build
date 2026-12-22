import SwiftUI

/// First onboarding steps, laid out like the master password change: choose, then repeat.
/// The recovery key follows as step 3.
struct CreatePasswordView: View {
    let vault: VaultService
    let onCreated: () -> Void

    private enum Step: Int {
        case create, confirm
    }

    @State private var step = Step.create
    @State private var password = ""
    @State private var repeated = ""
    @State private var message: String?
    @FocusState private var focused: Bool

    private let policy = PasswordPolicy()

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                #if ZE_DEV
                    DevPasswordBanner()
                #endif
                FlowHeader(
                    icon: "key.fill", step: Text("Step \(step.rawValue + 1) of 3"), title: Text(title),
                    subtitle: subtitle, isError: message != nil)
                content
                    .id(step)
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .trailing).combined(with: .opacity),
                            removal: .move(edge: .leading).combined(with: .opacity)))
                    .padding(.top, 24)
            }
            .padding(.top, 8)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom) { actions.background(Theme.canvas) }
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                Button("Back", systemImage: "chevron.backward", action: back)
                    .disabled(vault.isWorking)
                Spacer()
            }
            .padding(.horizontal)
            .padding(.top, 4)
        }
        .animation(.snappy, value: step)
        .autoFocus($focused, id: step)
    }

    private var title: LocalizedStringKey {
        switch step {
        case .create: "Create a master password"
        case .confirm: "Repeat the password"
        }
    }

    private var subtitle: String {
        if let message { return message }
        return switch step {
        case .create: String(localized: "It encrypts everything in your vault.")
        case .confirm: String(localized: "Enter the same password again.")
        }
    }

    /// Fields scroll with the header; the buttons stay above the keyboard.
    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch step {
            case .create:
                PasswordInput(
                    title: "Master password", text: $password, contentType: .newPassword,
                    onSubmit: next, focus: $focused)
                StrengthMeter(evaluation: policy.evaluate(password))
                VStack(alignment: .leading, spacing: 6) {
                    Label("Why a strong password?", systemImage: "info.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.mint)
                    Text(
                        "A copy of the vault, for example a backup, can be attacked offline with unlimited attempts. A long password makes this impractical."
                    )
                    Text("Tip: four or five random words are strong and easy to remember.")
                        .foregroundStyle(.secondary)
                }
                .font(.footnote)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.fill.tertiary, in: .rect(cornerRadius: 16))
            case .confirm:
                PasswordInput(
                    title: "Repeat password", text: $repeated, contentType: .newPassword,
                    onSubmit: submit, focus: $focused)
                Label {
                    Text("This password cannot be reset. Without it and the recovery key, the data is lost.")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .font(.footnote)
            }
        }
        .padding(.horizontal, 24)
    }

    private var actions: some View {
        VStack(spacing: 12) {
            switch step {
            case .create:
                Button(action: next) {
                    Text("Continue").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .foregroundStyle(Theme.onAccent)
                .controlSize(.large)
                .disabled(!policy.evaluate(password).isAcceptable)
            case .confirm:
                Button(action: submit) {
                    Group {
                        if vault.isWorking {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text(vault.isCalibrating ? "Preparing…" : "Creating vault…")
                            }
                        } else {
                            Text("Create vault")
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .foregroundStyle(Theme.onAccent)
                .controlSize(.large)
                .disabled(repeated.isEmpty || vault.isWorking)
                Button("Choose another password", action: restart)
                    .foregroundStyle(Theme.mint)
                    .disabled(vault.isWorking)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
    }

    private func next() {
        guard policy.evaluate(password).isAcceptable else { return }
        message = nil
        step = .confirm
    }

    /// Repeat step: back to choosing. First step: back to the welcome screen.
    private func back() {
        message = nil
        if step == .confirm {
            repeated = ""
            step = .create
        } else {
            vault.cancelOnboarding()
        }
    }

    private func restart() {
        password = ""
        repeated = ""
        message = nil
        step = .create
    }

    private func submit() {
        guard !repeated.isEmpty, !vault.isWorking else { return }
        guard policy.canContinue(password: password, confirmation: repeated) else {
            restart()
            message = String(localized: "The passwords do not match.")
            return
        }
        let value = password
        password = ""
        repeated = ""
        message = nil
        Task {
            if let failure = await vault.createVault(password: value) {
                message = failure
                step = .create
            } else {
                onCreated()
            }
        }
    }
}

#if ZE_DEV
    /// Dev app only: reminds that any password works here. Not localized, never in store builds.
    private struct DevPasswordBanner: View {
        var body: some View {
            Text(verbatim: "DEV APP · min. 1 character")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(.red, in: .rect(cornerRadius: 10))
                .padding(.horizontal, 24)
                .padding(.bottom, 12)
        }
    }
#endif
