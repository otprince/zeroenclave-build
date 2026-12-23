import Foundation
import Observation
import UniformTypeIdentifiers

/// Coordinates a Files pick for the vault.
///
/// The picker is presented by `RootView` (it outlives lock and unlock) as a plain
/// `UIDocumentPickerViewController`, so neither a lock nor a SwiftUI presentation teardown can
/// leave it on screen with a dead "Open" button.
@Observable
final class FileImportQueue {
    /// Where a pick lands: a folder in Documents, or an album in the library.
    enum Target: Equatable {
        case documents(folderID: String?)
        case media(albumID: String?)
    }

    /// Set once the picker should open; cleared when it comes back.
    var isPresenting = false
    /// True when the picker has to travel in a sheet: the direct presentation found the screen busy.
    var needsSheet = false
    /// What the picker is for. Kept until the pick comes back, so the picker is never reconfigured
    /// mid-flight.
    private(set) var target: Target?
    /// Picked but not imported yet, because the picker returned while the vault was locked.
    private(set) var pendingURLs: [URL] = []
    private(set) var pendingTarget: Target?

    /// Types the picker offers: every file, in both places. A pick is stored even when nothing in
    /// the app can open it, so filtering the picker would only hide the user's own files.
    var pickerTypes: [UTType] { [.data] }

    func request(_ target: Target) {
        guard !isPresenting else { return }
        self.target = target
        // The button that asks sits in a menu that is still dismissing; presenting during that
        // dismissal hands the picker a presentation that never finishes, so the sheet waits for
        // the menu to go.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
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
        needsSheet = false
        guard !urls.isEmpty else { return }
        pendingURLs = urls
        pendingTarget = destination
    }

    func cancel() {
        isPresenting = false
        needsSheet = false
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