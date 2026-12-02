import Foundation
import Testing
import ZweiDomain
import ZweiSource

/// Forget redacts Source (ADR 0001): a "Forgotten" marker entry lists the entries it redacts, and Source rewrites
/// them in place, whether the marker was written here or synced in.
@Suite struct RedactionTests {
    func store(device: DeviceID = DeviceID("iphone")) throws -> SourceStore {
        try SourceStore.open(at: nil, device: device)
    }

    @Test func aForgottenMarkerRedactsTheWholeEntriesItLists() throws {
        let source = try store()
        let message = try source.append(.message("My PIN is 4721 periwinkle"))
        let reply = try source.append(
            NewEntry(kind: .reply, target: message.id, text: "Noted the periwinkle PIN", status: .complete))
        let kept = try source.append(.message("The bike is blue"))
        let reorders = source.reorderCount

        let marker = try source.append(.forgotten([message.id, reply.id]))

        #expect(marker.kind == .forgotten)
        let redacted = try #require(try source.entry(message.id))
        #expect(redacted.text.isEmpty)
        #expect(redacted.forgottenAt == marker.writtenAt)
        #expect(redacted.kind == .message)
        #expect(try source.entry(reply.id)?.text.isEmpty == true)
        #expect(try source.entry(reply.id)?.status == nil)
        #expect(try source.search("periwinkle", limit: 10).isEmpty)
        #expect(try source.entry(kept.id)?.text == "The bike is blue")
        #expect(source.redactedEntryIDs() == [message.id, reply.id])
        // Anything that caches Source by position (the kit conversation) must rebuild.
        #expect(source.reorderCount > reorders)
    }

    @Test func forgettingAnItemWipesEveryVersionOfItsText() throws {
        let source = try store()
        let v1 = ItemContent.make(service: .github, serviceID: "o/r#7", fullText: "Draft mentions quokka budget")
        let v2 = ItemContent.make(service: .github, serviceID: "o/r#7", fullText: "Draft mentions quokka budget, v2")
        try source.saveItemContent(v1)
        try source.saveItemContent(v2)
        let call = try source.append(NewEntry(kind: .toolCall, text: "github_read_pr"))
        let item = try source.append(
            NewEntry(
                kind: .item, target: call.id, text: "PR 7",
                item: ItemPayload(
                    service: .github, kind: .pullRequest, serviceID: "o/r#7", versionID: v2.versionID,
                    title: "PR 7", preview: "Draft mentions quokka")))

        try source.append(.forgotten([item.id], items: [ItemReference(service: .github, serviceID: "o/r#7")]))

        #expect(try source.itemContents(service: .github, serviceID: "o/r#7").isEmpty)
        #expect(try source.itemContent(for: v1.versionID) == nil)
        #expect(try source.entry(item.id)?.item == nil)
        #expect(try source.search("quokka", limit: 10).isEmpty)
    }

    @Test func aSyncedInMarkerRedactsHereAndALateEntryArrivesRedacted() throws {
        let mac = try store(device: DeviceID("mac"))
        let iPhone = try store()
        let message = try mac.append(.message("Secret wombat plan"))
        let late = try mac.append(NewEntry(kind: .reply, target: message.id, text: "Wombat noted", status: .complete))
        let marker = try mac.append(.forgotten([message.id, late.id]))

        try iPhone.insert(message)
        try iPhone.insert(marker)
        // The reply syncs in after the marker (its original copy, from a slow device).
        try iPhone.insert(SourceEntry(
            id: late.id, kind: .reply, writtenAt: late.writtenAt, device: late.device, target: message.id,
            text: "Wombat noted", status: .complete))

        #expect(try iPhone.entry(message.id)?.text.isEmpty == true)
        #expect(try iPhone.entry(late.id)?.text.isEmpty == true)
        #expect(try iPhone.search("wombat", limit: 10).isEmpty)
    }

    @Test func redactionSyncsAndLeavesNoContentInCloudKit() async throws {
        let server = FakeSyncServer()
        let phone = try store()
        let mac = try store(device: DeviceID("mac"))
        let phoneSync = SourceSync(source: phone, engineFactory: server.engineFactory())
        let macSync = SourceSync(source: mac, engineFactory: server.engineFactory())
        try await phoneSync.start()
        try await macSync.start()

        let secret = try mac.append(.message("Mac-side secret: aardvark"))
        let kept = try phone.append(.message("Phone-side note"))
        try await macSync.syncNow()
        try await phoneSync.syncNow()
        #expect(try phone.entry(secret.id)?.text == "Mac-side secret: aardvark")

        // Forget on the iPhone an entry the Mac wrote.
        let marker = try phone.append(.forgotten([secret.id]))
        try await phoneSync.syncNow()
        try await macSync.syncNow()

        #expect(try mac.entry(secret.id)?.isForgotten == true)
        #expect(try mac.search("aardvark", limit: 10).isEmpty)
        #expect(try mac.entry(marker.id)?.kind == .forgotten)
        let records = await server.records(inZone: SourceSyncSchema.zoneName)
        #expect(!records.contains { $0.id.name == secret.id.description })
        #expect(records.contains { $0.id.name == kept.id.description })
        #expect(records.contains { $0.id.name == marker.id.description })

        await phoneSync.stop()
        await macSync.stop()
    }
}
