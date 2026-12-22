import SwiftUI
import ZeroEnclaveCore

#if ZE_LINK

/// "What the cloud sees": the visible facts, then the real file list of the open vault.
struct LinkCloudSeesView: View {
    let vault: VaultService

    @Environment(LinkService.self) private var link
    @State private var files: [CloudFile]?

    var body: some View {
        Form {
            Section {
                fact("eye.fill", "Visible to iCloud", "Number, size and time of the files")
                fact("eye.slash.fill", "Not visible", "Photos, videos, documents, names, albums, dates and places")
            }
            if link.isOn, let files, !files.isEmpty {
                Section {
                    ForEach(files, id: \.id) { file in
                        HStack {
                            Text(verbatim: Self.shortID(file.id))
                            Spacer()
                            Text(verbatim: Self.size(file.size)).foregroundStyle(.secondary)
                        }
                        .font(.callout.monospaced())
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("Files of this vault in iCloud")
                } footer: {
                    Text("\(files.count) files · \(Self.size(files.reduce(0) { $0 + $1.size }))")
                }
            }
        }
        .navigationTitle("What the cloud sees")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: link.revision) {
            guard link.isOn else { return }
            files = await link.cloudFiles()
        }
    }

    private func fact(_ symbol: String, _ title: LocalizedStringKey, _ detail: LocalizedStringKey) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .foregroundStyle(Theme.mint)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// `3f/3fa91c0e…7b2d.zeo`
    static func shortID(_ id: String) -> String {
        id.count > 24 ? id.prefix(13) + "…" + id.suffix(8) : id
    }

    static func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}

/// "Important to know": behaviour that differs from a plain local vault.
struct LinkImportantView: View {
    let vault: VaultService

    var body: some View {
        Form {
            Section {
                line("arrow.triangle.2.circlepath", "Private Vault syncs while the app is open. iCloud finishes uploads in the background.")
                line("key.fill", "A new master password applies on every device.")
                line("faceid", "Face ID, PIN and intruder photo settings stay on each device.")
                line("exclamationmark.shield.fill", "The panic password erases the vault on this device.")
                line("externaldrive.fill", "Enclave Link is not a backup. The encrypted backup keeps a copy.")
                // Inner Enclaves travel with the pool; the main vault says nothing about them.
                if !vault.isMainVault {
                    line("square.stack.3d.up.fill", "Enclave Link transfers Inner Enclaves to all devices.")
                }
            }
        }
        .navigationTitle("Important to know")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func line(_ symbol: String, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol)
                .foregroundStyle(Theme.mint)
                .frame(width: 28)
                .accessibilityHidden(true)
            Text(text)
        }
    }
}

#endif
