import StoreKit
import SwiftUI
import UIKit
import ZeroEnclaveCore

#if ZE_LINK

/// Enclave Link page of the Settings tab: sales page, setup and, once on, status and controls.
struct EnclaveLinkPage: View {
    let vault: VaultService

    @Environment(LinkService.self) private var link
    @Environment(LinkPurchases.self) private var purchases
    @Environment(\.openURL) private var openURL
    @State private var flow = LinkPurchaseFlow()
    @State private var devices: [LinkDeviceInfo] = []
    @State private var showPlans = false
    @State private var showSetup = false
    @State private var showOpenNew = false
    @State private var showRotate = false
    @State private var showManage = false
    @State private var confirmTurnOff = false
    @State private var errorMessage: String?
    @State private var reconnecting = false
    @State private var counts: LinkService.Counts?

    var body: some View {
        Group {
            if link.isOn { activePage } else { salesPage }
        }
        .navigationTitle(Text(verbatim: "Enclave Link"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .sheet(isPresented: $showPlans) {
            LinkPlanPicker {
                // Lifetime next to a running subscription: cancelling is one tap away.
                guard purchases.subscriptionAfterLifetime else { return }
                Task {
                    try? await Task.sleep(for: .milliseconds(600))
                    showManage = true
                }
            }
        }
        .sheet(isPresented: $showSetup) {
            LinkSetupFlow(vault: vault, mode: .setup) { showSetup = false }
                .privacyCover()
        }
        .sheet(isPresented: $showOpenNew) {
            LinkSetupFlow(vault: vault, mode: .openNew) { showOpenNew = false }
                .privacyCover()
        }
        .sheet(isPresented: $showRotate) {
            RotateRecoveryFlow(vault: vault) {
                showRotate = false
                link.dismissNotice(.recoveryKeyLost)
            }
            .privacyCover()
        }
        .manageSubscriptionsSheet(isPresented: $showManage)
        .onChange(of: showManage) { _, shown in
            if !shown { Task { await purchases.refresh() } }
        }
        .confirmSheet(
            isPresented: $confirmTurnOff, systemImage: "exclamationmark.triangle.fill",
            title: "Turn off Enclave Link?", actions: turnOffActions
        )
        .alert(
            "Enclave Link",
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(errorMessage ?? "")
        }
        .task { await purchases.load() }
        .task { if !link.isOn { await link.checkRemote() } }
    }

    private func reconnect() {
        reconnecting = true
        Task {
            defer { reconnecting = false }
            do {
                try await link.enable()
            } catch {
                errorMessage = VaultService.message(for: error)
            }
        }
    }

    // MARK: Not on

    private var salesPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                hero
                VStack(alignment: .leading, spacing: 12) {
                    Text("How it works")
                        .font(.title3.bold())
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(Array(Self.features.enumerated()), id: \.element.icon) { index, f in
                            FeatureCard(icon: f.icon, title: f.title, detail: f.detail, tile: Theme.linkGradient)
                                .revealOnAppear(order: index + 1)
                        }
                    }
                }
                VStack(spacing: 0) {
                    infoLink("What the cloud sees", .linkCloud)
                    Divider().padding(.leading, 16)
                    infoLink("Important to know", .linkImportant)
                }
                .background(.background.secondary, in: .rect(cornerRadius: 16))
            }
            .padding()
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom) { callToAction }
    }

    private struct Feature {
        let icon: String
        let title: LocalizedStringResource
        let detail: LocalizedStringResource
    }

    private static let features: [Feature] = [
        Feature(
            icon: "lock.icloud.fill", title: "Only encrypted in iCloud",
            detail: "Private Vault encrypts everything on this device before it goes to iCloud."),
        Feature(
            icon: "person.crop.circle.badge.checkmark", title: "No extra account",
            detail: "Runs on your iCloud. Nothing to sign up for."),
        Feature(
            icon: "ipad.and.iphone", title: "The same vault everywhere",
            detail: "Every device opens it with the master password."),
        Feature(
            icon: "key.fill", title: "Your password stays here",
            detail: "The master password never leaves your device."),
    ]

    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    /// Same hero as the Premium page: the app logo, here with the sync symbol on it.
    private var hero: some View {
        ShowcaseHero(
            gradient: Theme.linkGradient, title: Text(verbatim: "Enclave Link"),
            subtitle: Text("Your vault on all your devices."),
            badge: badge
        ) {
            LinkMark(size: 80)
        }
        .revealOnAppear()
    }

    /// "Active" while a subscription renews, "Trial until …" in the free trial, "Active until …"
    /// once it is cancelled, "Purchased" for Lifetime.
    private var badge: Label<Text, Image>? {
        guard purchases.hasPurchase, let plan = purchases.activePlan else { return nil }
        let text: Text
        if plan == .lifetime {
            text = Text("Purchased")
        } else if !purchases.willRenew, let end = purchases.periodEnd {
            text = Text("Active until \(end.formatted(date: .long, time: .omitted))")
        } else if purchases.inTrial, let end = purchases.periodEnd {
            text = Text("Trial until \(end.formatted(date: .long, time: .omitted))")
        } else {
            text = Text("Active")
        }
        return Label { text } icon: { Image(systemName: "checkmark.seal.fill") }
    }

    private func infoLink(_ title: LocalizedStringKey, _ route: SettingsView.Route) -> some View {
        NavigationLink(value: route) {
            HStack {
                Text(title).foregroundStyle(Theme.ink)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(16)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    /// Demo screenshots leave out the store diagnostics of the dev app and the sandbox prices,
    /// whose storefront does not follow the screenshot language.
    private static var hidesDevDiagnostics: Bool {
        #if DEBUG
            DemoMode.isRequested
        #else
            false
        #endif
    }

    private var callToAction: some View {
        VStack(spacing: 10) {
            if purchases.hasLink, link.remoteMatchesLocal {
                // Same vault in iCloud (e.g. after a restore): nothing to choose, one tap.
                Button(action: reconnect) {
                    Group {
                        if reconnecting { ProgressView() } else { Text("Reconnect Enclave Link") }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .foregroundStyle(Theme.onAccent)
                .controlSize(.large)
                .disabled(reconnecting)
                Text("This vault is already in iCloud.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else if purchases.hasLink {
                Button { showSetup = true } label: {
                    Text("Set up Enclave Link").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .foregroundStyle(Theme.onAccent)
                .controlSize(.large)
            } else {
                Button { showPlans = true } label: {
                    Group {
                        if let trial = purchases.yearlyTrial {
                            Text("Try \(trial.formatted()) for free")
                        } else {
                            Text("Buy Enclave Link")
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .foregroundStyle(Theme.onAccent)
                .controlSize(.large)
                if let monthly = purchases.products[.monthly], let lifetime = purchases.products[.lifetime],
                   !Self.hidesDevDiagnostics {
                    Text("From \(monthly.displayPrice) a month or \(lifetime.displayPrice) once")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                #if ZE_DEV
                    if let failure = purchases.loadFailure, !Self.hidesDevDiagnostics {
                        Text(verbatim: failure)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .textSelection(.enabled)
                    }
                #endif
                if flow.pending {
                    Text("Waiting for approval.").font(.caption).multilineTextAlignment(.center)
                }
                if let message = flow.message {
                    Text(message).font(.caption).foregroundStyle(.red).multilineTextAlignment(.center)
                }
                Button("Restore purchases") { Task { _ = await flow.restore(purchases: purchases) } }
                    .font(.footnote)
                    .disabled(flow.busy)
            }
        }
        .padding(16)
        .frame(maxWidth: 520)
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    // MARK: On

    private var attentions: [LinkAttention] {
        LinkAttention.current(link: link, purchases: purchases)
    }

    private var activePage: some View {
        Form {
            Section {
                hero
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
            if link.pauseReason == .dataMissing {
                Section { card(.dataMissing) }
            } else {
                Section { statusCard }
            }
            ForEach(attentions.filter { $0 != .dataMissing }) { item in
                Section { card(item) }
            }
            // Where the vault syncs; phase 1 has iCloud only, more ways come later.
            Section("Storage") {
                HStack(spacing: 12) {
                    Image(systemName: "icloud.fill")
                        .foregroundStyle(Theme.mint)
                        .frame(width: 28)
                        .accessibilityHidden(true)
                    Text(verbatim: "iCloud")
                    Spacer()
                    Text("Active").foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            if !devices.isEmpty {
                Section("Devices") {
                    ForEach(Array(devices.enumerated()), id: \.offset) { _, device in deviceRow(device) }
                }
            }
            planSection
            Section {
                NavigationLink(value: SettingsView.Route.linkCloud) { Text("What the cloud sees") }
                NavigationLink(value: SettingsView.Route.linkImportant) { Text("Important to know") }
            }
            Section {
                Button("Turn off Enclave Link…", role: .destructive) { confirmTurnOff = true }
            }
        }
        .task(id: link.lastSynced) {
            devices = await link.devices()
            let loaded = await link.syncedCounts()
            withAnimation { counts = loaded }
        }
    }

    private func card(_ item: LinkAttention) -> some View {
        LinkAttentionCard(
            item: item, onAction: perform,
            onDismiss: item.notice.map { notice in { link.dismissNotice(notice) } })
    }

    private var statusCard: some View {
        let percent = Int(link.shownPercent)
        let syncing = link.isEntitled && (link.status == .joining || (link.isActive && percent < 100))
        return VStack(spacing: 8) {
            // Only the sync arrows turn; the checkmark stays still.
            Image(systemName: statusSymbol)
                .font(.system(size: 40))
                .foregroundStyle(Theme.mint)
                .symbolEffect(.rotate, isActive: syncing && statusSymbol == "arrow.triangle.2.circlepath")
                .id(statusSymbol)
                .accessibilityHidden(true)
            Text(statusTitle).font(.title3.bold()).multilineTextAlignment(.center)
            if let counts, link.isEntitled {
                HStack(spacing: 0) {
                    stat(counts.photos, "Photos")
                    stat(counts.videos, "Videos")
                    stat(counts.documents, "Documents")
                }
                .padding(.vertical, 4)
            }
            if let lastSynced = link.lastSynced {
                Text("Last synced \(lastSynced.formatted(.relative(presentation: .named, unitsStyle: .wide)))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if syncing {
                ProgressView(value: Double(percent), total: 100)
                    .accessibilityLabel(statusTitle)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    /// One figure of the open vault in iCloud: number above, kind below.
    private func stat(_ value: Int, _ label: LocalizedStringKey) -> some View {
        VStack(spacing: 2) {
            Text(value, format: .number)
                .font(.title2.weight(.semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var statusSymbol: String {
        if !link.isEntitled { return "pause.circle.fill" }
        return switch link.status {
        case .active: link.shownPercent < 100 ? "arrow.triangle.2.circlepath" : "checkmark.circle.fill"
        case .joining: "arrow.triangle.2.circlepath"
        case .paused(.busy): "icloud.fill"
        default: "pause.circle.fill"
        }
    }

    private var statusTitle: LocalizedStringKey {
        let percent = Int(link.shownPercent)
        // Without a valid purchase nothing syncs, whatever the last state was.
        if !link.isEntitled { return "Paused" }
        switch link.status {
        case .active: return percent < 100 ? "Syncing… \(percent) %" : "Up to date"
        case .joining: return "Loading the vault… \(percent) %"
        case .paused(.busy): return "Waiting for iCloud"
        case .paused, .off: return "Paused"
        }
    }

    private func deviceRow(_ device: LinkDeviceInfo) -> some View {
        HStack(spacing: 14) {
            Image(systemName: device.model == "iPad" ? "ipad" : "iphone.gen3")
                .foregroundStyle(Theme.mint)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: device.name ?? device.model)
                if device.thisDevice {
                    Text("This device").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    let date = Date(timeIntervalSince1970: Double(device.lastActiveMs) / 1000)
                    Text("Last active \(date.formatted(.relative(presentation: .named, unitsStyle: .wide)))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var planSection: some View {
        if let plan = purchases.activePlan {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Plan")
                        if plan != .lifetime, let end = purchases.periodEnd {
                            let date = end.formatted(date: .abbreviated, time: .omitted)
                            if purchases.willRenew, let next = purchases.nextPlan {
                                // Apple switches to the cheaper plan at the end of the period.
                                Text("Changes to \(Text(LinkPlanPicker.title(next))) on \(date)")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            } else if purchases.willRenew, purchases.inTrial {
                                Text("Trial until \(date)").font(.subheadline).foregroundStyle(.secondary)
                            } else if purchases.willRenew {
                                Text("Renews on \(date)").font(.subheadline).foregroundStyle(.secondary)
                            } else {
                                Text("Ends on \(date)").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Spacer()
                    Text(LinkPlanPicker.title(plan)).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                if plan != .lifetime {
                    // Yearly and monthly switch within the subscription group; Lifetime is bought
                    // next to it and the subscription is cancelled in Settings.
                    Button("Change plan") { showPlans = true }
                    Button("Manage subscription") { showManage = true }
                }
            }
        }
    }

    // MARK: Actions

    private func perform(_ action: LinkAttention.Action) {
        switch action {
        case .uploadAgain: Task { await link.uploadAgain() }
        case .turnOff: confirmTurnOff = true
        case .openNewVault: showOpenNew = true
        case .keepVault: Task { await link.keepLocalVault() }
        case .createRecoveryKey: showRotate = true
        case .manageSubscription: showManage = true
        case .plans: showPlans = true
        }
    }

    private var turnOffActions: [ConfirmAction] {
        var actions = [
            ConfirmAction(
                title: "On this device only", detail: "The vault stays here. Other devices keep syncing."
            ) { turnOff(everywhere: false) }
        ]
        // Deleting the copy in iCloud is the main vault's call.
        if vault.isMainVault {
            actions.append(
                ConfirmAction(
                    title: "Everywhere and delete from iCloud", role: .destructive,
                    detail: "Every device keeps its vault. The data in iCloud is deleted."
                ) { turnOff(everywhere: true) })
        }
        return actions
    }

    private func turnOff(everywhere: Bool) {
        Task {
            do {
                try await link.disable(everywhere: everywhere)
            } catch {
                errorMessage = VaultService.message(for: error)
            }
        }
    }
}

#endif
