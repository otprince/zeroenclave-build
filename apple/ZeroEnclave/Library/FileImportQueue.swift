import Foundation
import Observation

/// Owns the Files picker request above the vault's unlocked screen.
///
/// The picker used to be presented by `UnlockedView`. When the vault locked while the picker was
/// open — the inactivity timer keeps running because touches inside the picker never reach the
/// app, and a memory warning locks at once — SwiftUI removed `UnlockedView` together with the
/// picker's presentation, so the picker stayed on screen with a dead "Open" button.
/// `RootView` presents the picker now, and a pick made while the vault is locked waits here until
/// the vault is open again.
@Observable
final class FileImportQueue {
    /// Drives the `fileImporter` in `RootView`.
    var isPresenting = false
    /// Folder that receives the next import; nil for none.
    private(set) var folderID: String?
    /// Picked but not imported yet, because the picker returned while the vault was locked.
    private(set) var pendingURLs: [URL] = []
    private(set) var pendingFolderID: String?
    /// Message of a failed picker round; shown by `UnlockedView`.
    var failure: String?

    func request(folderID: String?) {
        self.folderID = folderID
        isPresenting = true
    }

    func receive(_ result: Result<[URL], Error>) {
        let folder = folderID
        folderID = nil
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else { return }
            pendingURLs = urls
            pendingFolderID = folder
        case .failure(let error):
            failure = error.localizedDescription
        }
    }

    /// Hands the waiting pick over and clears it.
    func takePending() -> (urls: [URL], folderID: String?) {
        let taken = (pendingURLs, pendingFolderID)
        pendingURLs = []
        pendingFolderID = nil
        return taken
    }
}