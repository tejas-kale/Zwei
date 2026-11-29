import Foundation
import Testing
import ZweiCloud
import ZweiDomain
import ZweiEngine

/// Two devices (two engines, each with its own local store and working state) sharing one fake iCloud private
/// database.
@Suite struct CloudSyncTests {
    let cloud = InMemoryCloudDatabase()

    @Test func aChatStartedOnThePhoneAppearsOnTheMac() async throws {
        let phone = try await device(replies: .text("Noted: blue."))
        let chat = try await phone.engine.newChat()
        try await phone.engine.send("My bike is blue", label: .p1, in: chat.id)
        _ = try await phone.settledReply(in: chat.id)

        let mac = try await device()
        #expect(await mac.engine.chats().map(\.id) == [chat.id])
        #expect(await mac.engine.chats().first?.title == "My bike is blue")
        let messages = try await mac.engine.messages(in: chat.id)
        #expect(messages.map(\.text) == ["My bike is blue", "Noted: blue."])
        #expect(messages.map(\.label) == [.p1, nil])
        #expect(messages.map(\.author) == [nil, .applePrivateCloudCompute])
        #expect(messages.map(\.status) == [.complete, .complete])
    }

    @Test func theMacContinuesAPhoneChatWithItsWholeHistory() async throws {
        let phone = try await device(replies: .text("Noted: blue."))
        let chat = try await phone.engine.newChat()
        try await phone.engine.send("My bike is blue", label: .p1, in: chat.id)
        _ = try await phone.settledReply(in: chat.id)

        let macModel = ScriptedProvider.apple()
        let mac = try await device(macModel, replies: [.text("Blue.")])
        try await mac.engine.send("What colour is my bike?", label: .p1, in: chat.id)
        _ = try await mac.settledReply(in: chat.id)

        // The Mac's own working state starts from the synced history; the phone's never left the phone.
        #expect(
            macModel.requests.last?.transcript.map(\.text)
                == ["My bike is blue", "Noted: blue.", "What colour is my bike?"])
    }

    @Test func anOpenMacPicksUpNewChatsRenamesAndDeletesWhenItRefreshes() async throws {
        let phone = try await device(replies: .text("Noted: blue."))
        let mac = try await device()

        let chat = try await phone.engine.newChat()
        try await phone.engine.send("My bike is blue", label: .p1, in: chat.id)
        let reply = try await phone.settledReply(in: chat.id)
        try await mac.engine.refresh()
        #expect(await mac.engine.chats().map(\.title) == ["My bike is blue"])
        // A view folding the Mac's events shows the phone's messages.
        try await mac.waitFor(.chatListChanged(await mac.engine.chats()))
        #expect(mac.textAsShown(of: reply.id).last == "Noted: blue.")

        try await phone.engine.rename(chat.id, to: "Bike")
        try await mac.engine.refresh()
        #expect(await mac.engine.chats().map(\.title) == ["Bike"])

        try await phone.engine.delete(chat.id)
        try await mac.engine.refresh()
        #expect(await mac.engine.chats().isEmpty)
        try await mac.waitFor(.chatDeleted(chat.id))
        #expect(await cloud.current.isEmpty)
    }

    @Test func aRenameOrDeleteOnTheMacReachesThePhone() async throws {
        let phone = try await device(replies: .text("Noted."))
        let first = try await phone.engine.newChat()
        try await phone.engine.send("Trip to Pune", label: .p1, in: first.id)
        _ = try await phone.settledReply(in: first.id)
        let second = try await phone.engine.newChat(title: "Recipes")

        let mac = try await device()
        try await mac.engine.rename(first.id, to: "Pune")
        try await mac.engine.delete(second.id)
        try await phone.engine.refresh()

        #expect(await phone.engine.chats().map(\.title) == ["Pune"])
        await #expect(throws: ChatEngineError.chatNotFound(second.id)) { try await phone.engine.messages(in: second.id) }
    }

    @Test func contentIsWrittenOnlyToEncryptedFields() async throws {
        let phone = try await device(
            replies: .text("I will keep sk-or-v1-0123456789abcdef safe."),
            .failure("Rate limit reached: could not answer about sk-or-v1-0123456789abcdef"),
            // The P2 chat tries on-device, then PCC.
            .failure("Rate limit reached: could not answer about sk-or-v1-0123456789abcdef"))
        let chat = try await phone.engine.newChat()
        try await phone.engine.send("My OpenRouter key is sk-or-v1-0123456789abcdef", label: .p2, in: chat.id)
        _ = try await phone.settledReply(number: 1, in: chat.id)
        try await phone.engine.send("Did you keep it?", label: .p2, in: chat.id)
        _ = try await phone.settledReply(number: 2, in: chat.id)
        try await phone.engine.rename(chat.id, to: "Keys: sk-or-v1-0123456789abcdef")

        let writes = await cloud.writes
        #expect(!writes.isEmpty)
        // Content: the titles, message texts and the failure detail all went to encrypted fields...
        let encrypted = Set(writes.flatMap { $0.encrypted.values.compactMap(\.string) })
        #expect(encrypted.isSuperset(of: [
            "New chat", "My OpenRouter key is sk-or-v1-0123456789abcdef", "Keys: sk-or-v1-0123456789abcdef",
            "I will keep sk-or-v1-0123456789abcdef safe.", "Did you keep it?",
            "Rate limit reached: could not answer about sk-or-v1-0123456789abcdef",
        ]))
        // ...and no plain field holds any of it.
        let plainText = writes.flatMap { $0.plain.values.compactMap(\.string) }
        #expect(!plainText.contains { $0.contains("sk-or") || $0.contains("keep") || $0.contains("Keys") })
        // Each record type carries exactly these fields: metadata plain, content encrypted, and nothing else (no
        // working state, no tokens).
        let chats = writes.filter { $0.id.type == "Chat" }
        #expect(Set(chats.flatMap(\.plain.keys)) == [.createdAt, .updatedAt, .tier])
        #expect(Set(chats.flatMap(\.encrypted.keys)) == [.title])
        let messages = writes.filter { $0.id.type == "Message" }
        #expect(
            Set(messages.flatMap(\.plain.keys)) == [.chatID, .createdAt, .role, .label, .authorProvider, .authorModel, .status])
        #expect(Set(messages.flatMap(\.encrypted.keys)) == [.text, .failureDetail])
        #expect(Set(writes.map(\.id.type)) == ["Chat", "Message"])
    }

    @Test func labelsModelsAndOutcomesSyncAsPlainMetadata() async throws {
        // The first message taints the chat, so the second goes on-device and then to PCC, which both refuse.
        let phone = try await device(
            replies: .text("Hello."), .failure("The model refused: no"), .failure("The model refused: no"))
        let chat = try await phone.engine.newChat()
        try await phone.engine.send("Hi", label: .p2, in: chat.id)
        _ = try await phone.settledReply(number: 1, in: chat.id)
        try await phone.engine.send("Again", label: .p1, in: chat.id)
        _ = try await phone.settledReply(number: 2, in: chat.id)

        let messages = await cloud.current.filter { $0.id.type == "Message" }
            .sorted { ($0[plain: .createdAt]?.date ?? .distantPast) < ($1[plain: .createdAt]?.date ?? .distantPast) }
        #expect(messages.map { $0[plain: .label]?.string } == ["P2", nil, "P1", nil])
        #expect(messages.map { $0[plain: .authorModel]?.string } == [nil, "on-device", nil, "private-cloud-compute"])
        #expect(messages.map { $0[plain: .status]?.string } == ["complete", "complete", "complete", "failed.providerError"])

        let mac = try await device()
        #expect(try await mac.engine.messages(in: chat.id).last?.status == .failed(.providerError("The model refused: no")))
    }

    @Test func openRouterRefusalsSyncWithTheirDetailEncrypted() async throws {
        let openRouter = ScriptedOpenRouter()
        openRouter.script(.outOfCredits)
        let phone = try await EngineHarness.make(
            providers: [], routing: .byTier(privateCloudCompute: .missingEntitlement),
            store: SyncedChatStore(local: InMemoryChatStore(), cloud: cloud),
            openRouter: .scripted(openRouter, models: ["openai/gpt-5"]))
        let chat = try await phone.engine.newChat()
        try await phone.engine.send("Hi", label: .p0, in: chat.id)
        let refused = try await phone.settledReply(in: chat.id)
        guard case .failed(.spendingLimit(let detail)) = refused.status else {
            Issue.record("Expected a spending-limit failure, got \(refused.status)")
            return
        }

        let reply = await cloud.current.first { $0.id == ChatRecords.id(of: refused.id) }
        #expect(reply?[plain: .status]?.string == "failed.spendingLimit")
        #expect(reply?[encrypted: .failureDetail]?.string == detail)
        let mac = try await device()
        #expect(try await mac.engine.messages(in: chat.id).last?.status == .failed(.spendingLimit(detail)))
    }

    @Test func aReplyBeingWrittenSyncsOnlyOnceItSettles() async throws {
        let slow = ScriptedProvider.apple(tokensPerSecond: 20)
        let phone = try await device(slow, replies: [.text("A long and slowly streamed reply that takes a while.")])
        let chat = try await phone.engine.newChat()
        try await phone.engine.send("Tell me something", label: .p1, in: chat.id)
        try await phone.waitForStreaming(in: chat.id)

        let early = try await device()
        #expect(try await early.engine.messages(in: chat.id).map(\.role) == [.user])

        let reply = try await phone.settledReply(in: chat.id)
        try await early.engine.refresh()
        #expect(try await early.engine.messages(in: chat.id).last == reply)
    }

    @Test func thePhoneSeesTurnsTheMacAddedWhenItContinues() async throws {
        let phoneModel = ScriptedProvider.apple()
        let phone = try await device(phoneModel, replies: [.text("Noted: blue."), .text("Red now.")])
        let chat = try await phone.engine.newChat()
        try await phone.engine.send("My bike is blue", label: .p1, in: chat.id)
        _ = try await phone.settledReply(in: chat.id)

        let mac = try await device(replies: .text("Noted: red."))
        try await mac.engine.send("I painted it red", label: .p1, in: chat.id)
        _ = try await mac.settledReply(in: chat.id)

        try await phone.engine.refresh()
        try await phone.engine.send("What colour is it now?", label: .p1, in: chat.id)
        _ = try await phone.settledReply(number: 2, in: chat.id)
        #expect(
            phoneModel.requests.last?.transcript.map(\.text) == [
                "My bike is blue", "Noted: blue.", "I painted it red", "Noted: red.", "What colour is it now?",
            ])
    }

    @Test func changesMadeOfflineSyncOnceTheCloudIsBack() async throws {
        let phone = try await device(replies: .text("Noted."))
        await cloud.setOffline(true)
        let chat = try await phone.engine.newChat()
        try await phone.engine.send("Written on a plane", label: .p1, in: chat.id)
        let reply = try await phone.settledReply(in: chat.id)
        #expect(await cloud.writes.isEmpty)

        await cloud.setOffline(false)
        try await phone.engine.refresh()
        let mac = try await device()
        #expect(try await mac.engine.messages(in: chat.id).map(\.text) == ["Written on a plane", reply.text])
    }

    @Test func existingLocalChatsBackfillToCloudOnFirstLoad() async throws {
        // Pre-populate a local store before CloudKit sync is ever turned on.
        let localMac = InMemoryChatStore()
        let chatID = ChatID()
        let now = Date()
        let msg = ChatMessage(
            chatID: chatID, role: .user, text: "Pre-existing Mac chat", label: .p1, status: .complete, createdAt: now)
        await localMac.save(
            StoredChat(summary: ChatSummary(id: chatID, title: "Local chat", createdAt: now, tier: .p1), messages: [msg]))

        let macSynced = SyncedChatStore(local: localMac, cloud: cloud)
        let loaded = try await macSynced.loadChats()
        #expect(loaded.map(\.summary.id) == [chatID])
        let status = await macSynced.status
        #expect(status.lastSyncedAt != nil)
        #expect(!status.hasPendingChanges)
        #expect(status.lastError == nil)

        // Another device now sees the backfilled chat.
        let phone = try await device()
        #expect(await phone.engine.chats().map(\.id) == [chatID])
        #expect(try await phone.engine.messages(in: chatID).map(\.text) == ["Pre-existing Mac chat"])
    }

    @Test func toolResultsSyncOnlyInEncryptedFieldsAndAppearInSyncedApprovalCard() async throws {
        let emailTool = ChatTool(
            name: "read_email", description: "Read email", parameters: ["id": "Message ID"], outputTier: .p2
        ) { _ in
            "From: landlord@example.com\nSubject: Rent\nBody: Rent goes up to 1500 EUR."
        }
        let phoneApple = ScriptedProvider.apple()
        phoneApple.script(.toolCall("read_email", ["id": "m1"]), .text("Rent goes up to 1500 EUR."))
        let phone = try await EngineHarness.make(
            providers: [phoneApple], store: SyncedChatStore(local: InMemoryChatStore(), cloud: cloud),
            tools: [emailTool])
        let chat = try await phone.engine.newChat()
        try await phone.engine.send("Check my rent email", label: .p1, in: chat.id)
        _ = try await phone.settledReply(in: chat.id)

        // Tool results went only to the encrypted toolResults field, never to any plain field.
        let writes = await cloud.writes
        let plainStrings = writes.flatMap { $0.plain.values.compactMap(\.string) }
        #expect(!plainStrings.contains { $0.contains("1500 EUR") || $0.contains("landlord@example.com") })
        let encryptedToolPayloads = writes.compactMap { $0[encrypted: .toolResults]?.string }
        #expect(encryptedToolPayloads.contains { $0.contains("1500 EUR") })

        // On the Mac, continuing the synced P2 chat and reaching OpenRouter approval still shows the tool result.
        let macApple = ScriptedProvider.apple()
        macApple.script(.failure("The input exceeds the context window: 9000 tokens, limit 8192"), .failure("PCC is down"))
        let openRouter = ScriptedOpenRouter()
        let mac = try await EngineHarness.make(
            providers: [macApple], store: SyncedChatStore(local: InMemoryChatStore(), cloud: cloud),
            openRouter: .scripted(openRouter, models: [OpenRouterTests.sonnet]))
        try await mac.engine.send("Draft a reply", label: .p1, in: chat.id)
        let approval = try await mac.approvalRequest(number: 1, in: chat.id)
        #expect(approval.transcript.contains {
            $0.role == .tool(name: "read_email") && $0.text.contains("1500 EUR")
        })
        try await mac.engine.deny(approval.id)
        _ = try await mac.settledReply(in: chat.id)
    }

    @Test func auditRecordsSyncAcrossDevicesWithZeroContentFields() async throws {
        let phoneAudit = SyncedAuditLog(local: InMemoryAuditLog(), cloud: cloud)
        let macAudit = SyncedAuditLog(local: InMemoryAuditLog(), cloud: cloud)

        let phoneApple = ScriptedProvider.apple()
        phoneApple.script(.text("Kept private."))
        let phone = try await EngineHarness.make(
            providers: [phoneApple],
            store: SyncedChatStore(local: InMemoryChatStore(), cloud: cloud),
            auditLog: phoneAudit)
        let chat = try await phone.engine.newChat()
        try await phone.engine.send("My secret IBAN is DE89370400440532013000", label: .p2, in: chat.id)
        _ = try await phone.settledReply(in: chat.id)

        let phoneRecords = try await eventually(.seconds(5)) {
            let records = try await phoneAudit.records()
            return records.isEmpty ? nil : records
        }
        #expect(phoneRecords.count == 1)

        // Cloud records for the audit log hold only content-free metadata: no encrypted fields, no text.
        let auditWrites = await cloud.writes.filter { $0.id.type == AuditRecords.recordType }
        #expect(auditWrites.count == 1)
        let written = try #require(auditWrites.first)
        #expect(written.encrypted.isEmpty)
        #expect(
            Set(written.plain.keys) == [
                .timestamp, .tier, .kind, .modelProvider, .modelName, .zeroRetention, .inputTokens, .outputTokens,
                .succeeded,
            ])
        let allStrings = written.plain.values.compactMap(\.string)
        #expect(!allStrings.contains { $0.contains("DE893704") || $0.contains("Kept private") })

        // The Mac pulls the phone's audit record.
        let macRecords = try await macAudit.records()
        #expect(macRecords == phoneRecords)

        // A call on the Mac syncs back to the phone, sorted oldest first with no duplicates.
        let macApple = ScriptedProvider.apple()
        macApple.script(.text("Mac answer."))
        let mac = try await EngineHarness.make(
            providers: [macApple],
            store: SyncedChatStore(local: InMemoryChatStore(), cloud: cloud),
            auditLog: macAudit)
        try await mac.engine.send("Follow-up on Mac", label: .p2, in: chat.id)
        _ = try await mac.settledReply(in: chat.id)

        let combinedOnPhone = try await eventually(.seconds(5)) {
            await phoneAudit.refresh()
            let records = try await phoneAudit.records()
            return records.count >= 2 ? records : nil
        }
        #expect(combinedOnPhone.count == 2)
        #expect(Set(combinedOnPhone.map(\.id)).count == 2)
        #expect(combinedOnPhone[0].time <= combinedOnPhone[1].time)
    }

    @Test func auditRecordsMadeOfflineSyncOnceTheCloudIsBack() async throws {
        let phoneAudit = SyncedAuditLog(local: InMemoryAuditLog(), cloud: cloud)
        let macAudit = SyncedAuditLog(local: InMemoryAuditLog(), cloud: cloud)

        await cloud.setOffline(true)
        let record = AuditRecord(
            time: Date(), tier: .p2, kind: .classify, model: .appleOnDevice,
            zeroRetention: true, tokensIn: 12, tokensOut: 4, succeeded: true)
        try await phoneAudit.append(record)
        #expect(await phoneAudit.hasPendingChanges)
        #expect(await cloud.writes.filter { $0.id.type == AuditRecords.recordType }.isEmpty)

        await cloud.setOffline(false)
        await phoneAudit.refresh()
        #expect(await !phoneAudit.hasPendingChanges)

        let macRecords = try await macAudit.records()
        #expect(macRecords == [record])
    }

    // MARK: Helpers

    /// A device: its own engine, local store and in-memory working state, syncing through the shared cloud.
    func device(replies: ScriptedReply...) async throws -> EngineHarness {
        try await device(ScriptedProvider.apple(), replies: replies)
    }

    func device(_ apple: ScriptedProvider, replies: [ScriptedReply] = []) async throws -> EngineHarness {
        for reply in replies { apple.script(reply) }
        return try await EngineHarness.make(
            providers: [apple],
            store: SyncedChatStore(local: InMemoryChatStore(), cloud: cloud))
    }
}
