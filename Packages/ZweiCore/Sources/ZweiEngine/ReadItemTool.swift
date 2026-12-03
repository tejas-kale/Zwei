import Foundation
import ZweiDomain
import ZweiSource

/// Built-in `read_item(id, page)` tool that returns an Item's stored full text in ~8K-token pages, plus the
/// formatter connector tools use to return details, preview and Item ID to the Brain.
enum ReadItemTool {
    static let name = "read_item"

    static let guidance =
        "Connector tools return details, a preview and an Item ID for each Item. When you need more of an Item's full text, call read_item(id, page) with its Item ID and a 1-based page number. "
        + "The person already sees every tool call's results as a collapsed card they can open, so never reproduce "
        + "a result list in your reply: answer the question in a few lines and mention only the Items that matter "
        + "to it, citing those as the connector's guidance asks."

    static func make(source: SourceStore, pageSize: Int = ItemPaging.defaultPageSizeChars) -> ChatTool {
        ChatTool(
            name: name,
            description:
                "Read one ~8K-token page of an Item's stored full text by its Item ID (returned by Gmail, GitHub or X tools). Pages are 1-based.",
            parameters: [
                "id": "The Item ID returned by a connector tool",
                "page": "1-based page number to read (e.g. '1')",
            ]
        ) { arguments in
            let rawID = (arguments["id"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawID.isEmpty else {
                return ChatToolOutput(text: "Please provide an Item ID.")
            }

            let rawPage = (arguments["page"] ?? "1").trimmingCharacters(in: .whitespacesAndNewlines)
            let pageNumber: Int
            if rawPage.isEmpty {
                pageNumber = 1
            } else if let parsed = Int(rawPage), parsed >= 1 {
                pageNumber = parsed
            } else {
                return ChatToolOutput(text: "Invalid page number '\(rawPage)'. Provide a positive integer (1 or greater).")
            }

            let resolved: (title: String, url: URL?, content: ItemContent)?
            if let uuid = UUID(uuidString: rawID),
                let entry = try source.entry(SourceEntryID(uuid)),
                let payload = entry.item,
                let content = try source.itemContent(for: payload.versionID)
            {
                resolved = (payload.title, payload.url, content)
            } else if let content = try source.itemContent(for: ItemVersionID(rawID)) {
                resolved = (content.serviceID, nil, content)
            } else {
                resolved = nil
            }

            guard let resolved else {
                return ChatToolOutput(text: "Item not found: \(rawID).")
            }

            let totalPages = ItemPaging.pageCount(of: resolved.content.text, pageSize: pageSize)
            guard let page = ItemPaging.page(resolved.content.text, number: pageNumber, pageSize: pageSize) else {
                return ChatToolOutput(
                    text: "Page \(pageNumber) is out of range for item \(rawID) (item has \(totalPages) page(s)).")
            }

            var header: [String] = [
                "Item: \(resolved.title) (ID: \(rawID))",
                "Page \(page.pageNumber) of \(page.totalPages)",
            ]
            if resolved.content.isTruncated {
                if let url = resolved.url {
                    header.append("Note: Full text was cut at 256 KB. Original: \(url.absoluteString)")
                } else {
                    header.append("Note: Full text was cut at 256 KB.")
                }
            }

            var sections = [header.joined(separator: "\n"), page.text]
            if page.pageNumber < page.totalPages {
                sections.append(
                    "More pages available. Call read_item(id: \"\(rawID)\", page: \"\(page.pageNumber + 1)\") to read the next page."
                )
            }
            return ChatToolOutput(text: sections.joined(separator: "\n\n"))
        }
    }
}

/// Formats stored Item entries for the Brain: details, preview, service link, attachments, and Item ID.
enum ItemSummaryFormatter {
    struct StoredItem {
        let entry: SourceEntry
        let payload: ItemPayload
        let pageCount: Int
    }

    static func format(items: [StoredItem], footer: String? = nil) -> String {
        let blocks = items.enumerated().map { index, stored -> String in
            let payload = stored.payload
            var lines: [String] = [
                "[\(index + 1)] \(payload.title)",
                "Item ID: \(stored.entry.id)",
            ]
            for detail in payload.details where !detail.value.isEmpty {
                lines.append("\(detail.label): \(detail.value)")
            }
            if let url = payload.url {
                lines.append("Link: \(url.absoluteString)")
            }
            if !payload.attachments.isEmpty {
                let summary = payload.attachments.map { att -> String in
                    let size = att.sizeBytes.map { ", \(formatBytes($0))" } ?? ""
                    return "\(att.name) (\(att.mimeType)\(size))"
                }.joined(separator: ", ")
                lines.append("Attachments: \(summary)")
            }
            if !payload.preview.isEmpty {
                lines.append("Preview: \(payload.preview)")
            }
            if payload.fullTextBytes > payload.preview.utf8.count || payload.isTruncated {
                let cutNote = payload.isTruncated ? " (cut at 256 KB)" : ""
                lines.append(
                    "Full text: call read_item(id: \"\(stored.entry.id)\", page: \"1\") (\(stored.pageCount) page(s)\(cutNote))."
                )
            }
            return lines.joined(separator: "\n")
        }
        var output = blocks.joined(separator: "\n\n")
        if let footer, !footer.isEmpty {
            output += "\n\n\(footer)"
        }
        return output
    }

    private static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024 { return String(format: "%.0f KB", kb) }
        return String(format: "%.1f MB", kb / 1024.0)
    }
}
