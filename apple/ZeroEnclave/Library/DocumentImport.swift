import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UIKit
import UniformTypeIdentifiers

/// A file picked in the Files app, of any type. The picker works in copy mode, so the file is read
/// from the app's own temporary copy, which is deleted once the import is done.
///
/// Nothing is refused: a file the app cannot show is still stored with its own bytes, so a pick is
/// never dropped just because no viewer understands it.
struct PickedFileSource: ImportSource {
    let url: URL

    var suggestedName: String? { url.lastPathComponent }
    var assetIdentifier: String? { nil }

    func withFile<T: Sendable>(
        _ body: @escaping @Sendable (URL, UTType) async throws -> T
    ) async throws -> T {
        // Files hands out security-scoped URLs. A file that already sits in the app's own
        // container needs no scope, and asking for one just returns false.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // The picker copies the file into the app's tmp directory; only the encrypted object may
        // stay, so the plaintext copy goes as soon as the import is done.
        defer { Self.removePickedCopy(at: url) }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
            !isDirectory.boolValue
        else { throw ImportError.unsupported }

        return try await body(url, Self.type(of: url))
    }

    /// Type of a picked file: the declared type, then the extension, then the bytes themselves.
    /// Files saved by WeChat or Safari often carry no suffix at all, so sniffing is the last word.
    private static func type(of url: URL) -> UTType {
        if let declared = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
            !isGeneric(declared)
        {
            return declared
        }
        if let byExtension = UTType(filenameExtension: url.pathExtension),
            !isGeneric(byExtension)
        {
            return byExtension
        }
        if CGPDFDocument(url as CFURL) != nil { return .pdf }
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let identifier = CGImageSourceGetType(source) as String?,
            let sniffed = UTType(identifier)
        {
            return sniffed
        }
        return .data
    }

    /// Types that say nothing about the file: every type conforms to `.item`, so only an exact
    /// match means "no idea what this is".
    private static func isGeneric(_ type: UTType) -> Bool {
        type == .data || type == .item || type == .content || type == .file
    }

    /// Removes a picked copy, but never a file the user keeps: only paths inside the app's own
    /// temporary directory are touched.
    private static func removePickedCopy(at url: URL) {
        var tmp = FileManager.default.temporaryDirectory.standardizedFileURL.path
        if !tmp.hasSuffix("/") { tmp += "/" }
        guard url.standardizedFileURL.path.hasPrefix(tmp) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// A scan built in memory; it never touches the disk before encryption.
struct ScannedDocumentSource: ImportSource {
    let pdf: Data
    let name: String

    var suggestedName: String? { name }
    var assetIdentifier: String? { nil }

    func withFile<T: Sendable>(
        _ body: @escaping @Sendable (URL, UTType) async throws -> T
    ) async throws -> T {
        throw ImportError.unsupported
    }
}

enum DocumentPDF {
    /// Builds one PDF from scanned pages, entirely in memory.
    static func make(pages: [UIImage]) -> Data? {
        let document = PDFDocument()
        for (index, image) in pages.enumerated() {
            guard let page = PDFPage(image: image) else { return nil }
            document.insert(page, at: index)
        }
        return document.pageCount > 0 ? document.dataRepresentation() : nil
    }

    /// Default name of a new scan, e.g. "Scan 17.11.2026 14.05".
    static func scanName(date: Date = .now) -> String {
        let stamp = date.formatted(.dateTime.day().month(.twoDigits).year().hour().minute())
        let safe = stamp.replacingOccurrences(of: ":", with: ".").replacingOccurrences(of: "/", with: ".")
        return String(localized: "Scan \(safe)") + ".pdf"
    }

    /// Page count and JPEG thumbnails of the first page, never throwing.
    ///
    /// A preview is not the document: a locked PDF, a file Core Graphics refuses to parse or a
    /// page that cannot be rasterised must not fail the import. The vault stores the bytes and
    /// shows a neutral placeholder; PDFKit gets a second chance before the placeholder is used.
    static func thumbnails(
        _ document: CGPDFDocument?, file: URL? = nil
    ) -> (pages: UInt64?, small: Data, large: Data) {
        var pages = document.map { UInt64($0.numberOfPages) }
        if let document, document.isUnlocked, let page = document.page(at: 1),
            let small = try? render(page, maxPixel: ThumbnailGenerator.smallSide),
            let large = try? render(page, maxPixel: ThumbnailGenerator.largeSide)
        {
            return (pages, small, large)
        }
        // PDFKit reads files Core Graphics gives up on.
        if let file, let kit = PDFDocument(url: file), let page = kit.page(at: 0) {
            if pages == nil || pages == 0 { pages = UInt64(kit.pageCount) }
            if let small = jpeg(from: page, maxPixel: ThumbnailGenerator.smallSide),
                let large = jpeg(from: page, maxPixel: ThumbnailGenerator.largeSide)
            {
                return (pages, small, large)
            }
        }
        return (
            (pages ?? 0) > 0 ? pages : nil, placeholderData(ThumbnailGenerator.smallSide),
            placeholderData(ThumbnailGenerator.largeSide)
        )
    }

    /// Renders one PDFKit page into a JPEG thumbnail.
    private static func jpeg(from page: PDFPage, maxPixel: Int) -> Data? {
        let box = page.bounds(for: .cropBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let scale = CGFloat(maxPixel) / max(box.width, box.height)
        let size = CGSize(width: (box.width * scale).rounded(), height: (box.height * scale).rounded())
        return page.thumbnail(of: size, for: .cropBox).jpegData(compressionQuality: 0.8)
    }

    /// Neutral thumbnails for a file no renderer understands. The bytes are kept all the same.
    static func fileThumbnails() -> (small: Data, large: Data) {
        (
            placeholderData(ThumbnailGenerator.smallSide, symbol: "doc"),
            placeholderData(ThumbnailGenerator.largeSide, symbol: "doc")
        )
    }

    /// Placeholder that can never fail; the plain grey one is only a last resort.
    private static func placeholderData(_ maxPixel: Int, symbol: String = "lock.doc") -> Data {
        if let data = try? placeholder(maxPixel, symbol: symbol) { return data }
        let size = CGSize(width: (CGFloat(maxPixel) / 1.414).rounded(), height: CGFloat(maxPixel))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor(white: 0.94, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return image.jpegData(compressionQuality: 0.7) ?? Data()
    }

    private static func render(_ page: CGPDFPage, maxPixel: Int) throws -> Data {
        let box = page.getBoxRect(.cropBox)
        let rotated = page.rotationAngle % 180 != 0
        let size = rotated ? CGSize(width: box.height, height: box.width) : box.size
        guard size.width > 0, size.height > 0 else { throw ThumbnailError.unreadable }
        let scale = CGFloat(maxPixel) / max(size.width, size.height)
        let pixels = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: pixels, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: pixels))
            let cg = context.cgContext
            // PDF space is bottom-up; flip and let the page transform handle rotation and the crop box.
            cg.translateBy(x: 0, y: pixels.height)
            cg.scaleBy(x: 1, y: -1)
            cg.concatenate(
                page.getDrawingTransform(
                    .cropBox, rect: CGRect(origin: .zero, size: pixels), rotate: 0, preserveAspectRatio: true))
            cg.drawPDFPage(page)
        }
        guard let cgImage = image.cgImage else { throw ThumbnailError.encodingFailed }
        return try ThumbnailGenerator.encode(cgImage)
    }

    private static func placeholder(_ maxPixel: Int, symbol: String = "lock.doc") throws -> Data {
        let pixels = CGSize(width: (CGFloat(maxPixel) / 1.414).rounded(), height: CGFloat(maxPixel))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: pixels, format: format).image { context in
            UIColor(white: 0.94, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: pixels))
            let config = UIImage.SymbolConfiguration(pointSize: pixels.width * 0.3, weight: .regular)
            if let symbol = UIImage(systemName: symbol, withConfiguration: config)?
                .withTintColor(.gray, renderingMode: .alwaysOriginal)
            {
                let origin = CGPoint(
                    x: (pixels.width - symbol.size.width) / 2, y: (pixels.height - symbol.size.height) / 2)
                symbol.draw(at: origin)
            }
        }
        guard let cgImage = image.cgImage else { throw ThumbnailError.encodingFailed }
        return try ThumbnailGenerator.encode(cgImage)
    }
}
