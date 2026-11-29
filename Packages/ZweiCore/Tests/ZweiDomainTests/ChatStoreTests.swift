import Foundation
import Testing
import ZweiDomain

@Suite struct ChatStoreTests {
    @Test func aFileStoreKeepsChatsAcrossInstances() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zwei-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let summary = ChatSummary(title: "Groceries", createdAt: created)
        let message = ChatMessage(
            chatID: summary.id, role: .assistant, text: "Buy milk.", author: .appleOnDevice, status: .failed(.timedOut),
            createdAt: created)
        try await JSONFileChatStore(directory: directory).save(StoredChat(summary: summary, messages: [message]))

        let reopened = JSONFileChatStore(directory: directory)
        let chats = try await reopened.loadChats()

        #expect(chats == [StoredChat(summary: summary, messages: [message])])
        try await reopened.delete(summary.id)
        #expect(try await JSONFileChatStore(directory: directory).loadChats().isEmpty)
    }
}
