import Foundation
import Observation

/// Owns the Files picker request above the vault's unlocked screen.
///
/// The picker is presented by `RootView` (it outlives lock and unlock) and is a plain
/// `UIDocumentPickerViewController`, so neither a lock nor a SwiftUI presentation teardown can
/// leave it on screen with a dead "Open" button.
@Observable
final class FileImportQueue {
    /// Drives the picker sheet in `RootView`.
    var isPresenting = false
    /// Folder that receives the next import; nil for none.
    private(set) var folderID: String?
    /// Picked but not imported yet, because the picker returned while the vault was locked.
    private(set) var pendingURLs: [URL] = []
    private(set) var pendingFolderID: String?
    func request(folderID: String?) {
        guard !isPresenting else { return }
        self.folderID = folderID
        // The button that asks usually sits in a menu that is still dismissing; presenting in the
        // same run loop can hand the picker a presentation that never gets its confirmation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.isPresenting = true
        }
    }

    func receive(_ urls: [URL]) {
        let folder = folderID
        folderID = nil
        isPresenting = false
        guard !urls.isEmpty else { return }
        pendingURLs = urls
        pendingFolderID = folder
    }

    func cancel() {
        folderID = nil
        isPresenting = false
    }

    /// Hands the waiting pick over and clears it.
    func takePending() -> (urls: [URL], folderID: String?) {
        let taken = (pendingURLs, pendingFolderID)
        pendingURLs = []
        pendingFolderID = nil
        return taken
    }
}