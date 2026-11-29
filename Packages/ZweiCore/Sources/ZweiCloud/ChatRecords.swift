import Foundation
import ZweiDomain

/// How chats map to CloudKit records: one `Chat` record per chat and one `Message` record per message, named by
/// their ids. Content (titles, message text, failure details) goes to encrypted fields; metadata stays plain.
///
/// Never mapped: the chat's working state (the kit's per-device conversation id) and replies still being written,
/// which sync once they settle.
public enum ChatRecords {
    public static let chatType = "Chat"
    public static let messageType = "Message"

    public static func id(of chat: ChatID) -> CloudRecordID { CloudRecordID(type: chatType, name: chat.rawValue) }
    public static func id(of message: MessageID) -> CloudRecordID {
        CloudRecordID(type: messageType, name: message.rawValue)
    }

    /// The records for a chat: its `Chat` record, then one per settled message.
    public static func records(for chat: StoredChat) -> [CloudRecord] {
        [record(for: chat.summary)] + chat.messages.filter { $0.status != .streaming }.map(record(for:))
    }

    static func record(for summary: ChatSummary) -> CloudRecord {
        var record = CloudRecord(id: id(of: summary.id))
        record[plain: .createdAt] = .date(summary.createdAt)
        record[plain: .updatedAt] = .date(summary.updatedAt)
        record[encrypted: .title] = .string(summary.title)
        record[plain: .tier] = .string(summary.tier.name)
        return record
    }

    static func record(for message: ChatMessage) -> CloudRecord {
        var record = CloudRecord(id: id(of: message.id))
        record[plain: .chatID] = .string(message.chatID.rawValue)
        record[plain: .createdAt] = .date(message.createdAt)
        record[plain: .role] = .string(message.role.rawValue)
        record[plain: .label] = message.label.map { .string($0.name) }
        record[plain: .authorProvider] = message.author.map { .string($0.provider) }
        record[plain: .authorModel] = message.author.map { .string($0.model) }
        let (status, detail) = encode(message.status)
        record[plain: .status] = .string(status)
        record[encrypted: .failureDetail] = detail.map(CloudValue.string)
        record[encrypted: .text] = .string(message.text)
        if !message.toolResults.isEmpty || !message.citations.isEmpty,
            let encoded = encodeToolPayload(toolResults: message.toolResults, citations: message.citations)
        {
            record[encrypted: .toolResults] = .string(encoded)
        }
        return record
    }

    static func summary(from record: CloudRecord) -> ChatSummary? {
        guard record.id.type == chatType, let createdAt = record[plain: .createdAt]?.date else { return nil }
        return ChatSummary(
            id: ChatID(record.id.name), title: record[encrypted: .title]?.string ?? "", createdAt: createdAt,
            updatedAt: record[plain: .updatedAt]?.date,
            // A record without a tier (from a build before taint) reads as P1; merging never lowers a known tier.
            tier: record[plain: .tier]?.string.flatMap(tier(named:)) ?? .p1)
    }

    private static func tier(named name: String) -> Tier? { Tier.allCases.first { $0.name == name } }

    static func message(from record: CloudRecord) -> ChatMessage? {
        guard record.id.type == messageType, let chat = record[plain: .chatID]?.string,
            let createdAt = record[plain: .createdAt]?.date,
            let role = record[plain: .role]?.string.flatMap(Role.init(rawValue:)),
            let status = record[plain: .status]?.string.flatMap({
                decode($0, detail: record[encrypted: .failureDetail]?.string)
            })
        else { return nil }
        let author: ModelID? =
            if let provider = record[plain: .authorProvider]?.string, let model = record[plain: .authorModel]?.string {
                ModelID(provider: provider, model: model)
            } else { nil }
        let payload = record[encrypted: .toolResults]?.string.flatMap(decodeToolPayload)
        return ChatMessage(
            id: MessageID(record.id.name), chatID: ChatID(chat), role: role,
            text: record[encrypted: .text]?.string ?? "",
            label: record[plain: .label]?.string.flatMap(tier(named:)),
            author: author, status: status, createdAt: createdAt,
            toolResults: payload?.toolResults ?? [], citations: payload?.citations ?? [])
    }

    private struct ToolPayload: Codable {
        var toolResults: [ToolResultRecord]
        var citations: [EmailCitation]
    }

    private static func encodeToolPayload(toolResults: [ToolResultRecord], citations: [EmailCitation]) -> String? {
        let payload = ToolPayload(toolResults: toolResults, citations: citations)
        guard let data = try? JSONEncoder().encode(payload) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func decodeToolPayload(_ raw: String) -> ToolPayload? {
        try? JSONDecoder().decode(ToolPayload.self, from: Data(raw.utf8))
    }

    static func chatID(of record: CloudRecord) -> ChatID? {
        record[plain: .chatID]?.string.map(ChatID.init)
    }

    private static func encode(_ status: MessageStatus) -> (String, String?) {
        switch status {
        case .streaming: ("streaming", nil)
        case .complete: ("complete", nil)
        case .stopped: ("stopped", nil)
        case .failed(.timedOut): ("failed.timedOut", nil)
        case .failed(.interrupted): ("failed.interrupted", nil)
        case .failed(.providerError(let detail)): ("failed.providerError", detail)
        case .failed(.zeroRetentionRequired): ("failed.zeroRetentionRequired", nil)
        case .failed(.spendingLimit(let detail)): ("failed.spendingLimit", detail)
        case .failed(.noModelAvailable): ("failed.noModelAvailable", nil)
        case .failed(.approvalDenied): ("failed.approvalDenied", nil)
        }
    }

    private static func decode(_ status: String, detail: String?) -> MessageStatus? {
        switch status {
        case "complete": .complete
        case "stopped": .stopped
        case "failed.timedOut": .failed(.timedOut)
        case "failed.interrupted": .failed(.interrupted)
        case "failed.providerError": .failed(.providerError(detail ?? ""))
        case "failed.zeroRetentionRequired": .failed(.zeroRetentionRequired)
        case "failed.spendingLimit": .failed(.spendingLimit(detail ?? ""))
        case "failed.noModelAvailable": .failed(.noModelAvailable)
        case "failed.approvalDenied": .failed(.approvalDenied)
        default: nil
        }
    }
}
