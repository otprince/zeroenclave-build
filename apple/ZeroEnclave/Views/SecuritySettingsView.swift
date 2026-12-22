import SwiftUI

/// Face ID, PIN, master password, recovery key, auto-lock, panic password and Inner Enclave.
/// In the Inner Enclave the main-vault rows are shown but disabled.
struct SecuritySettingsView: View {
    let vault: VaultService

    @Environment(Entitlements.self) private var entitlements
    @State private var gate = PremiumGate()
    @State private var showEnableFaceID = false
    @State private var showEnablePin = false
    @State private var showChangePassword = false
    @State private var showRotateRecovery = false
    @State private var cameraDenied = false

    var body: some View {
        Form {
            faceIDSection

            Section {
                Button {
                    showChangePassword = true
                } label: {
                    sheetRow("Change master password", systemName: "key.fill")
                }
                .foregroundStyle(.primary)
                Button {
                    showRotateRecovery = true
                } label: {
                    sheetRow("Show new recovery key", systemName: "lifepreserver.fill")
                }
                .foregroundStyle(.primary)
            } footer: {
                Text("The old recovery key stops working.")
            }

            Section {
                Picker(
                    selection: Binding(
                        get: { vault.inactivityMinutes }, set: { vault.setInactivityMinutes($0) })
                ) {
                    ForEach(VaultService.inactivityChoices, id: \.self) { minutes in
                        Text(minutes == 1 ? "1 minute" : "\(minutes) minutes").tag(minutes)
                    }
                } label: {
                    SettingsLabel(title: "Lock after", systemName: "lock.fill")
                }
            } footer: {
                Text("Private Vault locks the vault immediately when you leave the app.")
            }

            innerEnclaveSection

            intruderSection

            Section {
                NavigationLink(value: SettingsView.Route.duress) {
                    HStack(spacing: 14) {
                        SettingsIcon(systemName: "flame.fill", tint: .red)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("Panic password")
                                PremiumBadge()
                            }
                            Text("Wipes the vault if you are forced to unlock it.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(vault.duressEnabled ? "On" : "Off").foregroundStyle(.secondary)
                    }
                }
                .disabled(!vault.isMainVault)
            } footer: {
                mainVaultOnlyFooter
            }
        }
        .navigationTitle("Security")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $gate.isPresentingRequired) {
            PremiumRequiredSheet(feature: gate.requested)
                .privacyCover()
        }
        .sheet(isPresented: $showEnableFaceID) {
            EnableFaceIDView(vault: vault) { showEnableFaceID = false }
                .privacyCover()
        }
        .sheet(isPresented: $showEnablePin) {
            EnablePinView(vault: vault) { showEnablePin = false }
                .privacyCover()
        }
        .sheet(isPresented: $showChangePassword) {
            ChangePasswordFlow(vault: vault) { showChangePassword = false }
                .privacyCover()
        }
        .sheet(isPresented: $showRotateRecovery) {
            RotateRecoveryFlow(vault: vault) { showRotateRecovery = false }
                .privacyCover()
        }
        .onAppear { vault.refreshBiometricAvailability() }
    }

    private var faceIDSection: some View {
        Section {
            Toggle(isOn: Binding(get: { vault.biometricEnabled }, set: setFaceID)) {
                HStack(spacing: 14) {
                    SettingsIcon(systemName: "faceid")
                    Text("Unlock with Face ID")
                    PremiumBadge()
                }
            }
            .tint(Theme.mint)
            .disabled(vault.isWorking || !vault.isMainVault)
            // A disabled toggle keeps its custom label at full strength; match the other rows.
            .opacity(vault.isMainVault ? 1 : 0.5)
            // A notice of its own, right under the switch it concerns: it reports the device's
            // state and must not read like the description of the switch.
            if let faceIDNotice {
                Notice(verbatim: faceIDNotice, tone: .warning)
            }
            Toggle(isOn: Binding(get: { vault.pinEnabled }, set: setPin)) {
                HStack(spacing: 14) {
                    SettingsIcon(systemName: "circle.grid.3x3.fill")
                    Text("Unlock with PIN")
                    PremiumBadge()
                }
            }
            .tint(Theme.mint)
            .disabled(vault.isWorking || !vault.isMainVault)
            // A disabled toggle keeps its custom label at full strength; match the other rows.
            .opacity(vault.isMainVault ? 1 : 0.5)
        } footer: {
            mainVaultOnlyFooter
        }
    }

    /// Why Face ID cannot be used right now; nil when it works.
    private var faceIDNotice: String? {
        guard vault.isMainVault else { return nil }
        if let text = VaultService.message(for: vault.biometricAvailability) { return text }
        return vault.biometricBlocked ? String(localized: UnlockView.pausedText) : nil
    }

    private var intruderSection: some View {
        Section {
            Toggle(isOn: Binding(get: { vault.intruderEnabled }, set: setIntruder)) {
                HStack(spacing: 14) {
                    SettingsIcon(systemName: "exclamationmark.shield.fill", tint: .orange)
                    Text("Intruder photo")
                    PremiumBadge()
                }
            }
            .tint(Theme.mint)
            .disabled(vault.isWorking || !vault.isMainVault)
            // A disabled toggle keeps its custom label at full strength; match the other rows.
            .opacity(vault.isMainVault ? 1 : 0.5)
            if cameraDenied {
                Button("Allow camera access in Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
        } footer: {
            if vault.isMainVault {
                Text("Takes a photo whenever someone tries to get into your vault.")
            } else {
                mainVaultOnlyFooter
            }
        }
        .onAppear { cameraDenied = vault.intruderEnabled && !IntruderCamera.isAuthorized }
    }

    /// Same row in every vault; only the main vault opens the page that sets one up.
    private var innerEnclaveSection: some View {
        Section {
            NavigationLink(value: SettingsView.Route.innerEnclave) {
                HStack(spacing: 14) {
                    SettingsIcon(systemName: "lock.rectangle.stack.fill", tint: .indigo)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(verbatim: "Inner Enclave")
                            PremiumBadge()
                        }
                        // Inside an Inner Enclave the second line is its state: which one is open.
                        Group {
                            if vault.isMainVault {
                                Text("A hidden vault only you know about.")
                            } else {
                                Text("Inner Enclave \(Int(vault.vaultSlot))")
                            }
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(!vault.isMainVault || vault.isReadOnly)
        } footer: {
            mainVaultOnlyFooter
        }
    }

    @ViewBuilder private var mainVaultOnlyFooter: some View {
        if !vault.isMainVault {
            Text("Available only in the main vault.")
        }
    }

    /// The camera is asked for here, never on the lock screen; without access the switch stays off.
    private func setIntruder(_ on: Bool) {
        guard on else {
            cameraDenied = false
            Task { _ = await vault.setIntruderPhotos(false) }
            return
        }
        gate.perform(.intruderAlert, entitlements: entitlements) {
            Task {
                var allowed = IntruderCamera.isAuthorized
                if !allowed, !IntruderCamera.isDenied { allowed = await IntruderCamera.requestAccess() }
                cameraDenied = !allowed
                if allowed { _ = await vault.setIntruderPhotos(true) }
            }
        }
    }

    private func setPin(_ on: Bool) {
        if on {
            gate.perform(.biometricUnlock, entitlements: entitlements) { showEnablePin = true }
        } else {
            Task { _ = await vault.disablePin() }
        }
    }

    private func setFaceID(_ on: Bool) {
        if on {
            gate.perform(.biometricUnlock, entitlements: entitlements) { showEnableFaceID = true }
        } else {
            Task { _ = await vault.disableBiometrics() }
        }
    }

    /// Row that opens a step flow in a sheet; looks like a navigation row.
    private func sheetRow(_ title: LocalizedStringKey, systemName: String) -> some View {
        HStack {
            SettingsLabel(title: title, systemName: systemName)
            Spacer()
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(.rect)
    }
}
