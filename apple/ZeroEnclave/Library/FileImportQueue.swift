import Foundation
import Observation
import UniformTypeIdentifiers

/// Owns the Files picker request above the vault's unlocked screen.
///
/// The picker is presented by `RootView` (it outlives lock and unlock) and is a plain
/// `UIDocumentPickerViewController`, so neither a lock nor a SwiftUI presentation teardown can
/// leave it on screen with a dead "Open" button.
@Observable
final class FileImportQueue {
    /// Where a pick lands: a folder in Documents, or an album in the library.
    enum Target: Equatable {
        case documents(folderID: String?)
        case media(albumID: String?)
    }

    /// Drives the picker sheet in `RootView`.
    var isPresenting = false
    /// What the picker that is (or is about to be) up is for. Kept while the sheet is dismissing
    /// so the picker never reconfigures mid-flight; replaced by the next `request`.
    private(set) var target: Target?
    /// Picked but not imported yet, because the picker returned while the vault was locked.
    private(set) var pendingURLs: [URL] = []
    private(set) var pendingTarget: Target?

    /// Types the picker offers. Documents takes PDFs only; the library takes photos and videos,
    /// because "Import from Files" there is the way to bring in a picture stored anywhere.
    /// PDFs are not offered in the library: a document belongs in Documents, where it can be read.
    var pickerTypes: [UTType] {
        switch target {
        case .documents: return [.pdf]
        case .media, .none: return [.image, .movie]
        }
    }

    func request(_ target: Target) {
        guard !isPresenting else { return }
        self.target = target
        // The button that asks usually sits in a menu that is still dismissing; presenting in the
        // same run loop can hand the picker a presentation that never gets its confirmation.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.isPresenting = true
        }
    }

    /// A file handed over by another app (Files → share, Photos → share): it is a Documents pick by
    /// default, never the album picked last.
    func receiveExternal(_ urls: [URL]) {
        target = nil
        receive(urls)
    }

    func receive(_ urls: [URL]) {
        let destination = target
        isPresenting = false
        guard !urls.isEmpty else { return }
        pendingURLs = urls
        pendingTarget = destination
    }

    func cancel() {
        isPresenting = false
    }

    /// Hands the waiting pick over and clears it.
    func takePending() -> (urls: [URL], target: Target?) {
        let taken = (pendingURLs, pendingTarget)
        pendingURLs = []
        pendingTarget = nil
        target = nil
        return taken
    }
}