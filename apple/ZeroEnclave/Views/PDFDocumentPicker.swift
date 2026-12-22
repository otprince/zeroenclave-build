import SwiftUI
import UniformTypeIdentifiers

/// The Files picker, presented as a plain `UIDocumentPickerViewController` instead of through
/// SwiftUI's `.fileImporter`.
///
/// `.fileImporter` keeps the picker on a SwiftUI-managed presentation whose delegate dies with
/// the hosting view; when that happens the picker stays on screen and its "Open" button does
/// nothing. Here the controller owns the delegate for as long as the sheet is up, so a tap on
/// "Open" always lands somewhere.
struct PDFDocumentPicker: UIViewControllerRepresentable {
    /// Offered types: PDFs in Documents, photos and videos (plus PDFs) in the library.
    let contentTypes: [UTType]
    let onPicked: ([URL]) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // Copy mode: the system copies the pick into the app's own container and hands back a
        // plain URL. Open-in-place (`asCopy: false`) needs the app to be allowed to open documents
        // in place; without that the picker accepts the tap on "Open" and never returns anything.
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: contentTypes.isEmpty ? [.data] : contentTypes, asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {
        context.coordinator.onPicked = onPicked
        context.coordinator.onCancel = onCancel
    }

    func makeCoordinator() -> Coordinator { Coordinator(onPicked: onPicked, onCancel: onCancel) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var onPicked: ([URL]) -> Void
        var onCancel: () -> Void

        init(onPicked: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
            self.onPicked = onPicked
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPicked(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}