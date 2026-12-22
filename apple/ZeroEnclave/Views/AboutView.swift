import SwiftUI

/// Version, license and contact. Links open outside the app; the app has no server of its own.
struct AboutView: View {
    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    var body: some View {
        Form {
            Section {
                VStack(spacing: 8) {
                    AppMark(size: 72)
                    Text(verbatim: "Private Vault")
                        .font(.title2.weight(.bold))
                    Text(verbatim: "Private by design.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
            }

            Section {
                LabeledContent("Version", value: Self.version)
                LabeledContent("License") {
                    Text(verbatim: "Open Source (GPLv3)")
                }
            }

            Section {
                link("Community source code", systemName: "chevron.left.forwardslash.chevron.right",
                     to: URL(string: "https://github.com/otprince/zeroenclave-build")!)
            } footer: {
                Text("Independent community build, not affiliated with the upstream publisher. Vault data stays on this device unless you export it.")
            }
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func link(
        _ title: LocalizedStringKey, systemName: String, detail: String? = nil, to url: URL
    ) -> some View {
        Link(destination: url) {
            HStack {
                SettingsLabel(title: title, systemName: systemName)
                Spacer()
                if let detail {
                    Text(verbatim: detail)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Image(systemName: "arrow.up.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(Theme.ink)
    }
}
