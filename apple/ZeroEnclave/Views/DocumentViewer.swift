import PDFKit
import SwiftUI
import UIKit

/// Full-screen PDF viewer. The PDF is opened from decrypted data in memory and drawn inside
/// a secure canvas, so it is blank in screenshots, screen recordings and mirroring.
struct DocumentViewer: View {
    let store: LibraryStore
    let itemID: String

    @Environment(\.dismiss) private var dismiss
    @Environment(Entitlements.self) private var entitlements
    @State private var gate = PremiumGate()
    @State private var document: PDFDocument?
    /// Some files picked as documents are really photos (no suffix, or a PDF wrapper that does
    /// not parse); those open as pictures instead of showing an error.
    @State private var image: UIImage?
    @State private var failed = false
    @State private var needsPassword = false
    @State private var password = ""
    @State private var wrongPassword = false
    @State private var chromeHidden = false
    @State private var nameRequest: NameRequest?
    @State private var showFolders = false
    @State private var confirmDelete = false
    @State private var sharedFile: SharedFile?
    @State private var tempURL: URL?
    @State private var message: String?

    private var item: LibraryItem? { store.items.first { $0.id == itemID } }

    var body: some View {
        NavigationStack {
            content
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(item?.documentTitle ?? "")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(chromeHidden ? .hidden : .visible, for: .navigationBar, .bottomBar)
                .statusBarHidden(chromeHidden)
                .toolbar { toolbar }
        }
        .task { await load() }
        .onChange(of: item == nil) { _, gone in if gone { dismiss() } }
        .onDisappear(perform: removeSharedFile)
        .alert("PDF password", isPresented: $needsPassword) {
            SecureField("Password", text: $password)
            Button("Open") { unlock() }
            Button("Cancel", role: .cancel) { dismiss() }
        } message: {
            Text(
                wrongPassword
                    ? "Wrong password."
                    : "This PDF has its own password.")
        }
        .sheet(item: $nameRequest) { NameSheet(request: $0) }
        .confirmSheet(
            isPresented: $confirmDelete, systemImage: "trash", title: "Delete this document?",
            message: "Deleted items stay in the Trash for 30 days.",
            actions: [
                ConfirmAction(title: "Delete", role: .destructive) {
                    Task { if await store.trash(ids: [itemID]) { dismiss() } }
                }
            ])
        .sheet(isPresented: $showFolders) {
            MoveToFolderSheet(store: store, itemIDs: [itemID]) {}
        }
        .sheet(isPresented: $gate.isPresentingRequired) {
            PremiumRequiredSheet(feature: gate.requested)
        }
        .sheet(item: $sharedFile, onDismiss: removeSharedFile) { file in
            ShareSheet(url: file.url, onDone: removeSharedFile)
                .privacyCover()
        }
        .alert(
            "Document", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(message ?? "")
        }
    }

    @ViewBuilder
    private var content: some View {
        if let document, !document.isLocked {
            SecurePDFView(document: document) {
                withAnimation(.easeInOut(duration: 0.2)) { chromeHidden.toggle() }
            }
        } else if let image {
            ZoomableImage(image: image, isEnabled: true) {
                withAnimation(.easeInOut(duration: 0.2)) { chromeHidden.toggle() }
            }
            .accessibilityLabel(Text("Photo"))
        } else if failed {
            noPreview
        } else {
            ProgressView()
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Close", systemImage: "xmark") { dismiss() }
                .accessibilityLabel("Close document")
        }
        ToolbarItem(placement: .bottomBar) {
            Button("Share", systemImage: "square.and.arrow.up", action: share)
                .disabled(item == nil)
                .accessibilityLabel("Export original")
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Button("Rename", systemImage: "pencil") {
                nameRequest = NameRequest(
                    title: "Rename document", icon: "doc.text.fill", placeholder: "Name", confirm: "Rename",
                    initial: item?.documentTitle ?? ""
                ) { await store.renameDocument(id: itemID, to: $0) }
            }
            .disabled(item == nil)
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Button("Move", systemImage: "folder") { showFolders = true }
            .disabled(item == nil)
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = true }
                .disabled(item == nil)
        }
    }

    /// Nothing in the app can read this file, but the original is stored and can be taken out.
    private var noPreview: some View {
        ContentUnavailableView {
            Label("No preview", systemImage: "doc")
        } description: {
            Text(
                "\(item?.documentTitle ?? "") is stored with its original bytes, but this file type cannot be shown in the app."
            )
        } actions: {
            Button("Export original", systemImage: "square.and.arrow.up", action: share)
                .buttonStyle(.borderedProminent)
        }
    }

    private func load() async {
        guard let item, let data = await store.originalData(for: item) else {
            failed = true
            return
        }
        if let pdf = PDFDocument(data: data), pdf.pageCount > 0 {
            document = pdf
            needsPassword = pdf.isLocked
            return
        }
        if let photo = UIImage(data: data) {
            image = photo
            return
        }
        failed = true
    }

    private func unlock() {
        guard let document else { return }
        let ok = document.unlock(withPassword: password)
        password = ""
        if ok {
            // Re-assign so the view sees the unlocked state.
            self.document = nil
            self.document = document
            wrongPassword = false
        } else {
            wrongPassword = true
            needsPassword = true
        }
    }

    private func share() {
        guard let item else { return }
        Task {
            guard let data = await store.originalData(for: item) else {
                message = String(localized: "The item could not be read.")
                return
            }
            do {
                let url = try ItemExport.writeTemporary(data, name: ItemExport.fileName(for: item))
                tempURL = url
                sharedFile = SharedFile(url: url)
            } catch {
                message = String(localized: "The item could not be exported.")
            }
        }
    }

    private func removeSharedFile() {
        TemporaryFiles.remove(tempURL)
        tempURL = nil
        sharedFile = nil
    }
}

/// PDFKit view hosted in a secure canvas; a single tap calls `onTap`.
private struct SecurePDFView: UIViewRepresentable {
    let document: PDFDocument
    let onTap: () -> Void

    func makeUIView(context: Context) -> SecurePDFContainer {
        let container = SecurePDFContainer()
        container.tap.addTarget(context.coordinator, action: #selector(Coordinator.tapped))
        return container
    }

    func updateUIView(_ view: SecurePDFContainer, context: Context) {
        context.coordinator.onTap = onTap
        if view.pdfView.document !== document { view.pdfView.document = document }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onTap: onTap) }

    final class Coordinator: NSObject {
        var onTap: () -> Void

        init(onTap: @escaping () -> Void) {
            self.onTap = onTap
        }

        @objc func tapped() { onTap() }
    }
}

final class SecurePDFContainer: UIView, UIGestureRecognizerDelegate {
    let pdfView = PDFView()
    let tap = UITapGestureRecognizer()
    private let field = SecureCanvasField()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemBackground
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.pageShadowsEnabled = true
        pdfView.backgroundColor = .secondarySystemBackground
        tap.delegate = self
        pdfView.addGestureRecognizer(tap)
        field.canvas.addSubview(pdfView)
        addSubview(field)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        field.frame = bounds
        pdfView.frame = field.canvas.bounds
    }

    // PDFView has its own taps (links, double-tap zoom); the bar toggle runs alongside them.
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }
}
