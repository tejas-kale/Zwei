import Foundation
#if canImport(PDFKit)
    import PDFKit
#endif

/// Turns an attachment's bytes into text a model can read: PDFs through PDFKit (their text layer), plain-text formats
/// as UTF-8. Scanned PDFs with no text layer, images and other binary formats give nil.
public enum AttachmentText {
    /// Attachments larger than this are not downloaded.
    public static let maxBytes = 25 * 1024 * 1024

    /// Whether `mimeType` or `name` is a kind this can read.
    public static func isReadable(mimeType: String, name: String) -> Bool {
        isPDF(mimeType: mimeType, name: name) || isText(mimeType: mimeType, name: name)
    }

    /// The text of the attachment, or nil when it has none this can read.
    public static func text(from data: Data, mimeType: String, name: String) -> String? {
        if isPDF(mimeType: mimeType, name: name) { return pdfText(data) }
        if isText(mimeType: mimeType, name: name) {
            let text = String(decoding: data, as: UTF8.self)
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
        }
        return nil
    }

    static func isPDF(mimeType: String, name: String) -> Bool {
        mimeType.lowercased() == "application/pdf" || name.lowercased().hasSuffix(".pdf")
    }

    static func isText(mimeType: String, name: String) -> Bool {
        let type = mimeType.lowercased()
        if type.hasPrefix("text/") || type == "application/json" || type == "application/xml" { return true }
        let lower = name.lowercased()
        return [".txt", ".csv", ".md", ".json", ".xml", ".ics", ".html", ".htm"].contains { lower.hasSuffix($0) }
    }

    static func pdfText(_ data: Data) -> String? {
        #if canImport(PDFKit)
            guard let document = PDFDocument(data: data) else { return nil }
            var pages: [String] = []
            for index in 0..<document.pageCount {
                guard let page = document.page(at: index)?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !page.isEmpty
                else { continue }
                pages.append("--- Page \(index + 1) ---\n\(page)")
            }
            return pages.isEmpty ? nil : pages.joined(separator: "\n\n")
        #else
            return nil
        #endif
    }
}
