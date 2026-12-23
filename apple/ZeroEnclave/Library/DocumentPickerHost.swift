import UIKit
import UniformTypeIdentifiers

/// Presents the Files picker straight onto the screen instead of through a SwiftUI sheet.
///
/// A sheet has its own slide-up before the picker even starts connecting to its view service, which
/// is the part that makes "Import from Files" feel slow next to the Files app. Presented directly,
/// the picker takes the screen at once.
///
/// `present` reports whether it managed to present, so the caller can fall back to the sheet when
/// the screen is busy (a sheet closing, a cover coming up) and nothing would otherwise appear.
@MainActor
final class DocumentPickerHost: NSObject, UIDocumentPickerDelegate {
    static let shared = DocumentPickerHost()

    private weak var picker: UIDocumentPickerViewController?
    private var openedAt: Date?
    private var onPick: (([URL]) -> Void)?
    private var onCancel: (() -> Void)?

    /// True while the picker is on screen.
    var isPresenting: Bool { picker?.viewIfLoaded?.window != nil }

    @discardableResult
    func present(
        contentTypes: [UTType], onPick: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void
    ) -> Bool {
        guard !isPresenting, let host = Self.topViewController() else { return false }
        self.onPick = onPick
        self.onCancel = onCancel
        // Copy mode: the system copies the pick into the app's own container and hands back a plain
        // URL. Open-in-place needs the app to be allowed to open documents in place; without that
        // the picker accepts the tap on "Open" and never returns anything.
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: contentTypes.isEmpty ? [.data] : contentTypes, asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = self
        host.present(picker, animated: true)
        // UIKit accepts a presentation only when nothing else is in flight. If it did not take the
        // picker, say so and leave the screen untouched, so the caller can try again or use a sheet.
        guard host.presentedViewController === picker else {
            self.onPick = nil
            self.onCancel = nil
            return false
        }
        self.picker = picker
        openedAt = Date()
        return true
    }

    /// Takes the picker down without a word, for example when the app goes to the background: file
    /// names must not sit above the lock screen.
    func dismiss() {
        onPick = nil
        onCancel = nil
        openedAt = nil
        guard let picker else { return }
        self.picker = nil
        if picker.presentingViewController != nil { picker.dismiss(animated: false) }
    }

    /// Closes the picker when the app steps away, but never during the moment it opens: going
    /// inactive for a beat right after presenting must not yank it off the screen.
    @discardableResult
    func dismissAfterSettling() -> Bool {
        if let openedAt, Date().timeIntervalSince(openedAt) < 0.6 { return false }
        guard isPresenting else { return false }
        dismiss()
        return true
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let picked = onPick
        onPick = nil
        onCancel = nil
        // The import starts once the picker is off screen, or its result sheet would be presented
        // during the dismissal and never appear.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { picked?(urls) }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        let cancelled = onCancel
        onPick = nil
        onCancel = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { cancelled?() }
    }

    /// The controller that is really on screen: sheets and covers sit above the window's root, and a
    /// picker presented behind one of them never shows up.
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard
            let window = scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first,
            var top = window.rootViewController, top.viewIfLoaded?.window != nil
        else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}