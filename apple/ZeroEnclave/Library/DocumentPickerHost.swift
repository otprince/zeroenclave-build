import UIKit
import UniformTypeIdentifiers

/// Presents the Files picker straight onto the screen, without going through a SwiftUI sheet.
///
/// Wrapping `UIDocumentPickerViewController` in a sheet costs an extra presentation and its slide-up
/// animation before the picker starts enumerating files. Presented directly, the picker owns its own
/// delegate for as long as it is on screen, so "Open" always has somewhere to land.
@MainActor
final class DocumentPickerHost: NSObject, UIDocumentPickerDelegate {
    /// One host for the app: the picker keeps its delegate for as long as it is on screen.
    static let shared = DocumentPickerHost()

    private var onPicked: (([URL]) -> Void)?
    private var onCancel: (() -> Void)?
    private weak var picker: UIDocumentPickerViewController?

    /// True while the picker is on screen.
    var isPresenting: Bool { picker?.presentingViewController != nil }

    func present(
        contentTypes: [UTType], onPicked: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void
    ) {
        guard !isPresenting, let host = Self.topViewController() else {
            onCancel()
            return
        }
        self.onPicked = onPicked
        self.onCancel = onCancel
        // Copy mode: the system copies the pick into the app's own container and hands back a plain
        // URL. Open-in-place needs the app to be allowed to open documents in place; without that
        // the picker accepts the tap on "Open" and never returns anything.
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: contentTypes.isEmpty ? [.data] : contentTypes, asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = self
        picker.modalPresentationStyle = .fullScreen
        self.picker = picker
        host.present(picker, animated: true)
    }

    /// Takes the picker off screen at once, for example when the app leaves the foreground: file
    /// names must not end up in a snapshot, and a lock must never sit under an open browser.
    func dismiss() {
        onPicked = nil
        onCancel = nil
        guard let picker else { return }
        self.picker = nil
        if picker.presentingViewController != nil { picker.dismiss(animated: false) }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let picked = onPicked
        onPicked = nil
        onCancel = nil
        // The import starts only once the picker is off screen, or its result sheet would be
        // presented during the dismissal and never appear.
        if controller.presentingViewController != nil {
            controller.dismiss(animated: true) { picked?(urls) }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { picked?(urls) }
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        let cancelled = onCancel
        onPicked = nil
        onCancel = nil
        if controller.presentingViewController != nil {
            controller.dismiss(animated: true) { cancelled?() }
        } else {
            cancelled?()
        }
    }

    /// The controller that is really on screen: sheets and covers sit above the window's root, and a
    /// picker presented behind one of them never shows up.
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard
            var top = (scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first)?
                .rootViewController
        else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}