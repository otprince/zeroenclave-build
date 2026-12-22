import SwiftUI

/// The gallery of the unlocked vault.
struct UnlockedView: View {
    let vault: VaultService
    /// Files picker requests; `RootView` presents the picker so a lock cannot orphan it.
    let fileImports: FileImportQueue

    private enum Section: Hashable { case photos, documents, albums, trash, settings }

    /// What the viewer shows: the whole library, one album, or the trash.
    private struct ViewerTarget: Identifiable {
        let startID: String
        let albumID: String?
        var inTrash = false
        var id: String { startID }
    }

    private struct DocumentTarget: Identifiable {
        let id: String
    }

    @Environment(Entitlements.self) private var entitlements
    #if ZE_LINK
        @Environment(LinkService.self) private var link
    #endif
    @State private var store: LibraryStore
    @State private var importer: ImportCoordinator
    @State private var gate = PremiumGate()
    @State private var section = Section.photos
    @State private var showPicker = false
    @State private var showCamera = false
    /// Album that receives the items of the running or next import.
    @State private var importAlbumID: String?
    @State private var pickedSources: [any ImportSource] = []
    @State private var isSelecting = false
    @State private var selection = Set<String>()
    @State private var confirmDelete = false
    @State private var confirmDeleteDocuments = false
    @State private var showAddToAlbum = false
    @State private var viewing: ViewerTarget?
    @State private var viewingDocument: DocumentTarget?
    @State private var showScanner = false
    @State private var scannedPDF: Data?
    @State private var showAddToFolder = false
    /// Open folder levels of the Documents tab, for the path bar.
    @State private var documentsPath: [FolderRoute] = []
    @State private var albumsPath = NavigationPath()
    /// Folder that receives the next scan; nil for none.
    @State private var importFolderID: String?
    @State private var nameRequest: NameRequest?
    @State private var settingsPath = NavigationPath()
    @State private var showWhatsNew = false
    @State private var sharedFile: SharedFile?
    /// Kept apart from `sharedFile`, which is already nil when the sheet's dismiss handler runs.
    @State private var tempURL: URL?
    @State private var exportMessage: String?
    /// The read-only notice is shown once per unlock unless the user confirms the files.
    @State private var readOnlyNoticeDismissed = false

    init(vault: VaultService, fileImports: FileImportQueue) {
        self.vault = vault
        self.fileImports = fileImports
        let store = LibraryStore(vault: vault)
        _store = State(initialValue: store)
        _importer = State(initialValue: ImportCoordinator(vault: vault, store: store))
        #if DEBUG
            let demo: [String: Section] = [
                "albums": .albums, "trash": .trash, "documents": .documents, "settings": .settings,
                "encryption": .settings, "backup": .settings, "security": .settings, "intruders": .albums,
                "inner-enclave": .settings, "link": .settings,
            ]
            var routes: [String: [SettingsView.Route]] = [
                "encryption": [.encryption], "backup": [.backup], "security": [.security],
                "inner-enclave": [.security, .innerEnclave],
            ]
            #if ZE_LINK
                routes["link"] = [.link]
            #endif
            if DemoMode.isRequested, let screen = DemoMode.screen, let start = demo[screen] {
                _section = State(initialValue: start)
                if let route = routes[screen] {
                    _settingsPath = State(initialValue: NavigationPath(route))
                }
                if screen == "intruders" {
                    _albumsPath = State(initialValue: NavigationPath([IntrudersRoute()]))
                }
            }
        #endif
    }

    var body: some View {
        TabView(selection: sectionSelection) {
            Tab("All Photos", systemImage: "photo.on.rectangle", value: Section.photos) {
                NavigationStack {
                    photos
                        #if ZE_LINK
                            .safeAreaInset(edge: .top) { LinkLoadingCard() }
                        #endif
                        .navigationTitle("All Photos")
                        .toolbar { commonToolbar }
                        .toolbar { photosToolbar }
                        .toolbar(isSelecting ? .hidden : .visible, for: .tabBar)
                        .confirmSheet(
                            isPresented: $confirmDelete, systemImage: "trash",
                            title: "Delete \(selection.count) items?",
                            message: "Deleted items stay in the Trash for 30 days.",
                            actions: [
                                ConfirmAction(title: "Delete", role: .destructive, action: trashSelection)
                            ]
                        )
                        .safeAreaInset(edge: .bottom) { progressBar }
                }
            }
            Tab("Documents", systemImage: "doc.text", value: Section.documents) {
                NavigationStack(path: $documentsPath) {
                    documentsLevel(folderID: nil)
                    .toolbar { commonToolbar }
                    .navigationDestination(for: FolderRoute.self) { route in
                        documentsLevel(folderID: route.id)
                            .onDisappear {
                                isSelecting = false
                                selection = []
                            }
                    }
                    .confirmSheet(
                        isPresented: $confirmDeleteDocuments, systemImage: "trash",
                        title: "Delete \(selection.count) items?",
                        message: "Deleted items stay in the Trash for 30 days.",
                        actions: [
                            ConfirmAction(title: "Delete", role: .destructive, action: trashSelection)
                        ]
                    )
                    .safeAreaInset(edge: .bottom) { progressBar }
                }
            }
            Tab("Albums", systemImage: "rectangle.stack", value: Section.albums) {
                NavigationStack(path: $albumsPath) {
                    AlbumsView(store: store)
                    .navigationTitle("Albums")
                    .toolbar { commonToolbar }
                    .navigationDestination(for: AlbumRoute.self) { route in
                        AlbumDetailView(
                            store: store, albumID: route.id, isImporting: importer.isRunning,
                            onImport: { startImport(into: route.id) },
                            onImportFiles: { fileImports.request(.media(albumID: route.id)) },
                            onCapture: { startCapture(into: route.id) },
                            onOpen: { viewing = ViewerTarget(startID: $0.id, albumID: route.id) })
                    }
                    .navigationDestination(for: IntrudersRoute.self) { _ in
                        IntrudersView(store: store, onShare: share)
                    }
                    .safeAreaInset(edge: .bottom) { progressBar }
                }
            }
            Tab("Trash", systemImage: "trash", value: Section.trash) {
                NavigationStack {
                    TrashView(
                        store: store, gate: gate, isSelecting: $isSelecting, selection: $selection,
                        onOpen: { viewing = ViewerTarget(startID: $0.id, albumID: nil, inTrash: true) }
                    )
                    .navigationTitle("Trash")
                    .toolbar { lockToolbar }
                    .toolbar(isSelecting ? .hidden : .visible, for: .tabBar)
                }
            }
            .badge(store.trashed.count + store.trashedFolders.count)
            Tab("Settings", systemImage: "gearshape", value: Section.settings) {
                NavigationStack(path: $settingsPath) {
                    SettingsView(vault: vault)
                        .navigationTitle("Settings")
                        .toolbar { lockToolbar }
                }
            }
        }
        .task {
            await store.reload()
            await store.purgeExpired()
            // After the intruder report, if there is one; never on top of it.
            if WhatsNew.shouldShow(), vault.intruderReport == nil { showWhatsNew = true }
            #if DEBUG
                if DemoMode.isRequested, DemoMode.screen == "viewer", let first = store.photos.dropFirst(3).first {
                    viewing = ViewerTarget(startID: first.id, albumID: nil)
                }
            #endif
            // A pick made while the vault was locked is imported now that it is open again.
            startPendingFileImport()
        }
        .onChange(of: fileImports.pendingURLs) { startPendingFileImport() }
        .onChange(of: importer.isRunning) { _, running in if !running { startPendingFileImport() } }
        // The import starts only after the picker is fully dismissed: a quick import would
        // otherwise present its result sheet during the dismissal and break the presentation state.
        .fullScreenCover(
            isPresented: $showPicker,
            onDismiss: { startPickedImport() }
        ) {
            PhotoPicker { sources in
                pickedSources = sources
                showPicker = false
            }
            .ignoresSafeArea()
            .privacyCover()
        }
        .fullScreenCover(
            isPresented: $showCamera, onDismiss: { startPickedImport(fromCamera: true) }
        ) {
            CameraPicker { source in
                pickedSources = source.map { [$0] } ?? []
                showCamera = false
            }
            .ignoresSafeArea()
            .privacyCover()
        }
        .fullScreenCover(
            isPresented: $showScanner, onDismiss: startScanImport
        ) {
            DocumentScanner { pdf in
                scannedPDF = pdf
                showScanner = false
            }
            .ignoresSafeArea()
            .privacyCover()
        }
        .fullScreenCover(item: $viewingDocument) { target in
            DocumentViewer(store: store, itemID: target.id)
                .privacyCover()
        }
        .sheet(item: $nameRequest) { NameSheet(request: $0) }
        .sheet(isPresented: $showAddToFolder) {
            MoveToFolderSheet(store: store, itemIDs: selection) {
                selection = []
                isSelecting = false
            }
        }
        .sheet(isPresented: $showAddToAlbum) {
            AddToAlbumSheet(store: store, itemIDs: selection) {
                selection = []
                isSelecting = false
            }
        }
        .sheet(isPresented: $gate.isPresentingRequired) {
            PremiumRequiredSheet(feature: gate.requested)
        }
        .sheet(
            isPresented: Binding(
                get: { vault.isReadOnly && !readOnlyNoticeDismissed },
                set: { if !$0 { readOnlyNoticeDismissed = true } })
        ) {
            ReadOnlyNoticeSheet(vault: vault)
                .privacyCover()
        }
        .fullScreenCover(item: $viewing) { target in
            ViewerView(
                store: store, startID: target.startID, albumID: target.albumID, inTrash: target.inTrash
            )
            .privacyCover()
        }
        .sheet(
            isPresented: Binding(
                get: { importer.summary != nil }, set: { if !$0 { importer.summary = nil } })
        ) {
            if let summary = importer.summary {
                ImportResultSheet(summary: summary) { importer.summary = nil }
                    .privacyCover()
            }
        }
        .sheet(isPresented: $showWhatsNew) {
            WhatsNewSheet(
                canSetUpInnerEnclave: vault.isMainVault,
                onInnerEnclave: {
                    section = .settings
                    settingsPath = NavigationPath([SettingsView.Route.security, SettingsView.Route.innerEnclave])
                },
                onLink: {
                    #if ZE_LINK
                        section = .settings
                        settingsPath = NavigationPath([SettingsView.Route.link])
                    #endif
                },
                onPremium: {
                    section = .settings
                    settingsPath = NavigationPath([SettingsView.Route.premium])
                })
        }
        .sheet(item: Binding(get: { vault.intruderReport }, set: { vault.intruderReport = $0 })) { report in
            IntruderReportSheet(
                report: report,
                onShow: {
                    section = .albums
                    albumsPath = NavigationPath([IntrudersRoute()])
                },
                onDeleteAll: {
                    Task { _ = await store.deletePermanently(ids: Set(report.entries.map(\.id))) }
                })
            .task { await store.reload() }
        }
        .sheet(item: $sharedFile, onDismiss: removeSharedFile) { file in
            ShareSheet(url: file.url, onDone: removeSharedFile)
        }
        .alert(
            "Export", isPresented: Binding(get: { exportMessage != nil }, set: { if !$0 { exportMessage = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(exportMessage ?? "")
        }
        .onDisappear { importer.cancel() }
        #if ZE_LINK
            // A pass changed the library: another device added, moved or deleted items.
            .onChange(of: link.revision) { Task { await store.reload() } }
            .modifier(
                LinkAlertModifier {
                    section = .settings
                    settingsPath = NavigationPath([SettingsView.Route.link])
                })
        #endif
    }

    @ViewBuilder
    private var photos: some View {
        if store.photos.isEmpty {
            ContentUnavailableView {
                Label("No photos yet", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text("Photos and videos you add to the vault will appear here.")
            } actions: {
                Menu("Import") { importActions(into: nil) }
                    .buttonStyle(.glassProminent)
                    .foregroundStyle(Theme.onAccent)
            }
        } else {
            PhotoGrid(
                store: store, items: store.photos, isSelecting: isSelecting, selection: $selection,
                onOpen: { viewing = ViewerTarget(startID: $0.id, albumID: nil) },
                actions: GridActions(
                    share: share,
                    addToAlbum: { item in
                        gate.perform(.albums, entitlements: entitlements) {
                            selection = [item.id]
                            showAddToAlbum = true
                        }
                    },
                    delete: { item in
                        selection = [item.id]
                        confirmDelete = true
                    }))
        }
    }

    /// Albums are a premium feature; selecting the tab goes through the gate.
    private var sectionSelection: Binding<Section> {
        Binding(
            get: { section },
            set: { newValue in
                // The Albums tab also holds the trash, so it opens without premium;
                // creating an album and opening the trash go through the gate there.
                if newValue == .settings {
                    // Backup restore and import must not run alongside a photo import.
                    if !importer.isRunning { show(.settings) }
                } else {
                    show(newValue)
                }
            })
    }

    /// One level of the Documents tab; the root and every folder share the same view.
    private func documentsLevel(folderID: String?) -> some View {
        DocumentsView(
            store: store, folderID: folderID, isImporting: importer.isRunning,
            onScan: { folder in
                importFolderID = folder
                showScanner = true
            },
            onImportFiles: { folder in
                fileImports.request(.documents(folderID: folder))
            },
            onOpen: { viewingDocument = DocumentTarget(id: $0.id) }, actions: documentActions,
            onNavigate: { target in
                if let target, let index = documentsPath.firstIndex(where: { $0.id == target }) {
                    documentsPath.removeSubrange((index + 1)...)
                } else {
                    documentsPath.removeAll()
                }
            },
            onOpenFolder: { documentsPath.append(FolderRoute(id: $0)) },
            isSelecting: $isSelecting, selection: $selection
        )
        .toolbar { documentsSelectionToolbar }
        .toolbar(isSelecting ? .hidden : .visible, for: .tabBar)
    }

    /// Long-press actions on a document; deleting and adding to a folder reuse the selection sheets.
    private var documentActions: DocumentActions {
        DocumentActions(
            share: share,
            rename: { item in
                nameRequest = NameRequest(
                    title: "Rename document", icon: "doc.text.fill", placeholder: "Name", confirm: "Rename", initial: item.documentTitle
                ) { await store.renameDocument(id: item.id, to: $0) }
            },
            // The sheet gates folders itself; moving out to Unsorted needs no premium.
            move: { item in
                selection = [item.id]
                showAddToFolder = true
            },
            delete: { item in
                selection = [item.id]
                confirmDeleteDocuments = true
            })
    }

    /// Decrypts the original into a temporary file for the share sheet; removed when it closes.
    private func share(_ item: LibraryItem) {
        Task {
            guard let data = await store.originalData(for: item) else {
                exportMessage = String(localized: "The item could not be read.")
                return
            }
            do {
                let url = try ItemExport.writeTemporary(data, name: ItemExport.fileName(for: item))
                tempURL = url
                sharedFile = SharedFile(url: url)
            } catch {
                exportMessage = String(localized: "The item could not be exported.")
            }
        }
    }

    private func removeSharedFile() {
        TemporaryFiles.remove(tempURL)
        tempURL = nil
        sharedFile = nil
    }

    private func trashSelection() {
        let ids = selection
        Task {
            _ = await store.trash(ids: ids)
            selection = []
            isSelecting = false
        }
    }

    private func show(_ new: Section) {
        // A backup import in Settings may have changed the library.
        if section == .settings, new != .settings { Task { await store.reload() } }
        section = new
        isSelecting = false
        selection = []
    }

    private func startImport(into albumID: String?) {
        importAlbumID = albumID
        showPicker = true
    }

    private func startCapture(into albumID: String?) {
        importAlbumID = albumID
        showCamera = true
    }

    /// A scan is imported only after the scanner is fully dismissed, like picked photos.
    private func startScanImport() {
        guard let pdf = scannedPDF else { return }
        scannedPDF = nil
        importer.start(
            [ScannedDocumentSource(pdf: pdf, name: DocumentPDF.scanName())], albumID: importFolderID,
            reportSuccess: false)
        importFolderID = nil
    }

    private func startPickedImport(fromCamera: Bool = false) {
        let sources = pickedSources
        pickedSources = []
        importer.start(sources, albumID: importAlbumID, reportSuccess: !fromCamera)
        importAlbumID = nil
    }

    /// Imports a Files pick that was made while the vault was locked, once it is open again.
    private func startPendingFileImport() {
        guard !importer.isRunning, !fileImports.pendingURLs.isEmpty else { return }
        let pick = fileImports.takePending()
        let sources = pick.urls.map(PickedFileSource.init)
        switch pick.target {
        case .documents(let folder)?: importer.start(sources, albumID: folder)
        case .media(let album)?: importer.start(sources, albumID: album)
        // Files → share → Private Vault does not name a place; the type decides where it lands.
        case nil: importer.start(sources)
        }
    }

    @ViewBuilder
    private func importActions(into albumID: String?) -> some View {
        Button("Import from Photos", systemImage: "photo.on.rectangle") { startImport(into: albumID) }
        Button("Import from Files", systemImage: "folder") {
            fileImports.request(.media(albumID: albumID))
        }
        if CameraPicker.isAvailable {
            Button("Take Photo or Video", systemImage: "camera") { startCapture(into: albumID) }
        }
    }

    @ViewBuilder
    private var progressBar: some View {
        if importer.isRunning {
            HStack(spacing: 12) {
                ProgressView(value: Double(importer.done), total: Double(max(importer.total, 1)))
                Text("Importing \(min(importer.done + 1, importer.total)) of \(importer.total)")
                    .font(.footnote)
                Button("Cancel", role: .cancel) { importer.cancel() }
                    .font(.footnote)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
            .padding(.horizontal)
            .padding(.bottom, 8)
            .accessibilityElement(children: .combine)
        }
    }

    /// Top left of every tab: lock the vault.
    @ToolbarContentBuilder
    private var commonToolbar: some ToolbarContent {
        lockToolbar
    }

    @ToolbarContentBuilder
    private var lockToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Lock", systemImage: "lock.fill") { vault.lockManually() }
                .accessibilityLabel("Lock vault")
        }
    }

    @ToolbarContentBuilder
    private var documentsSelectionToolbar: some ToolbarContent {
        if isSelecting {
            ToolbarItem(placement: .primaryAction) {
                Button("Move", systemImage: "folder") { showAddToFolder = true }
                .disabled(selection.isEmpty)
                .accessibilityLabel("Move selected documents")
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Delete", systemImage: "trash", role: .destructive) { confirmDeleteDocuments = true }
                    .disabled(selection.isEmpty)
                    .accessibilityLabel("Delete selected items")
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Done") {
                    isSelecting = false
                    selection = []
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var photosToolbar: some ToolbarContent {
        if isSelecting {
            ToolbarItem(placement: .primaryAction) {
                Button("Add to album", systemImage: "rectangle.stack.badge.plus") {
                    gate.perform(.albums, entitlements: entitlements) { showAddToAlbum = true }
                }
                .disabled(selection.isEmpty)
                .accessibilityLabel("Add selected items to album")
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = true }
                    .disabled(selection.isEmpty)
                    .accessibilityLabel("Delete selected items")
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Done") {
                    isSelecting = false
                    selection = []
                }
            }
        } else {
            ToolbarItem(placement: .primaryAction) {
                Button("Select") { isSelecting = true }
                    .disabled(store.photos.isEmpty)
            }
            ToolbarItem(placement: .primaryAction) {
                Menu("Import", systemImage: "plus") { importActions(into: nil) }
                    .disabled(importer.isRunning)
                    .accessibilityLabel("Import photos and videos")
            }
        }
    }
}
