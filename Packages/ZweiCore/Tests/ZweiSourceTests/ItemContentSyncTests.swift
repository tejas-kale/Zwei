import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiSource

/// Items are read through SourceStore on either device; the cloud boundary is the same driver as Source entries.
@Suite struct ItemContentSyncTests {
    @Test func itemFullTextIsAvailableOnTheOtherDeviceAfterSync() async throws {
        let server = FakeSyncServer()
        let mac = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let phone = try SourceStore.open(at: nil, device: DeviceID("phone"))
        let macSync = SourceSync(source: mac, engineFactory: server.engineFactory())
        let phoneSync = SourceSync(source: phone, engineFactory: server.engineFactory())
        try await macSync.start()
        try await phoneSync.start()
        let content = ItemContent.make(service: .gmail, serviceID: "email", fullText: "The complete email, beyond its preview.")
        try mac.saveItemContent(content)
        let item = try mac.append(NewEntry(kind: .item, text: "Email preview", item: ItemPayload(
            service: .gmail, kind: .email, serviceID: content.serviceID, versionID: content.versionID,
            title: "Email", preview: "Email preview", fullTextBytes: content.byteCount)))
        try await macSync.syncNow()
        try await phoneSync.syncNow()
        #expect(try phone.entry(item.id)?.item?.versionID == content.versionID)
        #expect(try phone.itemContent(for: content.versionID) == content)
        await macSync.stop()
        await phoneSync.stop()
    }
    @Test func largeItemBodyIsExternalToTheInlineCloudRecordAndStillSyncs() async throws {
        let server = FakeSyncServer()
        let mac = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let phone = try SourceStore.open(at: nil, device: DeviceID("phone"))
        let content = ItemContent.make(service: .gmail, serviceID: "large-email",
                                      fullText: String(repeating: "Private email body. ", count: 8_000))
        try mac.saveItemContent(content)
        _ = try mac.append(NewEntry(kind: .item, text: "Preview", item: ItemPayload(
            service: .gmail, kind: .email, serviceID: content.serviceID, versionID: content.versionID,
            title: "Large email", preview: "Preview", fullTextBytes: content.byteCount)))
        let macSync = SourceSync(source: mac, engineFactory: server.engineFactory())
        let phoneSync = SourceSync(source: phone, engineFactory: server.engineFactory())
        try await macSync.start()
        try await phoneSync.start()
        try await macSync.syncNow()
        try await phoneSync.syncNow()
        let records = await server.records(inZone: SourceSyncSchema.zoneName)
        let body = try #require(records.first { $0.id == SourceSyncSchema.recordID(for: content.versionID) })
        let inlineData = body.encrypted.values.compactMap { value -> Data? in
            if case .data(let bytes) = value { return bytes }; return nil
        }
        #expect(inlineData.allSatisfy { $0.count <= ItemContent.cloudKitAssetThresholdBytes })
        #expect(body.plain.isEmpty)
        #expect(try phone.itemContent(for: content.versionID) == content)
        await macSync.stop()
        await phoneSync.stop()
    }

    @Test func forgettingAnItemDeletesEveryCloudBodyAndRejectsLateAssetReplay() async throws {
        let server = FakeSyncServer()
        let mac = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let phone = try SourceStore.open(at: nil, device: DeviceID("phone"))
        let macSync = SourceSync(source: mac, engineFactory: server.engineFactory())
        let phoneSync = SourceSync(source: phone, engineFactory: server.engineFactory())
        try await macSync.start()
        try await phoneSync.start()
        let old = ItemContent.make(service: .gmail, serviceID: "forgotten", fullText: "Private first version")
        let late = ItemContent.make(service: .gmail, serviceID: "forgotten", fullText: String(repeating: "Private later version ", count: 6_000))
        try mac.saveItemContent(old)
        let item = try mac.append(NewEntry(kind: .item, text: "Private preview", item: ItemPayload(
            service: .gmail, kind: .email, serviceID: old.serviceID, versionID: old.versionID,
            title: "Private title", preview: "Private preview")))
        try await macSync.syncNow()
        try await phoneSync.syncNow()
        let marker = try phone.append(.forgotten([item.id], items: [ItemReference(service: .gmail, serviceID: "forgotten")]))
        try await phoneSync.syncNow()
        try await macSync.syncNow()
        // A slow device replays an unseen version and Source entry after the marker. It must not resurrect either.
        let lateEntry = SourceEntry(kind: .item, writtenAt: item.writtenAt, device: DeviceID("slow-device"), text: "Private late preview",
            item: ItemPayload(service: .gmail, kind: .email, serviceID: late.serviceID, versionID: late.versionID,
                              title: "Private late title", preview: "Private late preview"))
        await server.seed(zone: SourceSyncSchema.zoneName, records: [try SourceSyncSchema.record(for: old),
            try SourceSyncSchema.record(for: late), try SourceSyncSchema.record(for: lateEntry)])
        try await phoneSync.syncNow()
        try await phoneSync.sendChanges()
        #expect(try phone.itemContents(service: .gmail, serviceID: "forgotten").isEmpty)
        #expect(try phone.entry(lateEntry.id)?.isForgotten == true)
        #expect(try phone.entry(marker.id) != nil)
        let bodies = await server.records(inZone: SourceSyncSchema.zoneName).filter { $0.id.type == SourceSyncSchema.itemContentRecordType }
        #expect(bodies.isEmpty)
        #expect(await server.records(inZone: SourceSyncSchema.zoneName).allSatisfy { $0.id.name != lateEntry.id.description })
        await macSync.stop()
        await phoneSync.stop()
    }

    @Test func appendingAnItemQueuesItsBodyForTheDriversAutomaticSend() async throws {
        let server = FakeSyncServer()
        let driver = Mutex<(any SyncEngineDriver)?>(nil)
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let sync = SourceSync(source: source, engineFactory: { state, delegate in
            let engine = try FakeSyncEngine(server: server, stateSerialization: state, delegate: delegate)
            driver.withLock { $0 = engine }
            return engine
        })
        try await sync.start()
        let content = ItemContent.make(service: .gmail, serviceID: "automatic", fullText: "The entire automatically synced body")
        try source.saveItemContent(content)
        _ = try source.append(NewEntry(kind: .item, text: "Preview", item: ItemPayload(
            service: .gmail, kind: .email, serviceID: content.serviceID, versionID: content.versionID,
            title: "Email", preview: "Preview")))
        let engine = try #require(driver.withLock { $0 })
        // CKSyncEngine automatically sends its pending queue. Do not call SourceSync.sendChanges(), which scans
        // for old unsent bodies and would hide a missing queue operation in the Source changes listener.
        for _ in 0..<100 {
            try await engine.sendChanges()
            if await server.records(inZone: SourceSyncSchema.zoneName).count == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let records = await server.records(inZone: SourceSyncSchema.zoneName)
        #expect(records.contains { $0.id == SourceSyncSchema.recordID(for: content.versionID) })
        #expect(records.filter { $0.id.type == SourceSyncSchema.entryRecordType }.count == 1)
        await sync.stop()
    }

    @Test func forgottenItemTombstonesSurviveClosingAndReopeningSource() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("item-forget-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Source.sqlite")
        let source = try SourceStore.open(at: url, device: DeviceID("phone"))
        let content = ItemContent.make(service: .gmail, serviceID: "forgotten", fullText: "Private body")
        try source.saveItemContent(content)
        let item = try source.append(NewEntry(kind: .item, text: "Private preview", item: ItemPayload(
            service: .gmail, kind: .email, serviceID: content.serviceID, versionID: content.versionID,
            title: "Private title", preview: "Private preview")))
        try source.append(.forgotten([item.id], items: [ItemReference(service: .gmail, serviceID: content.serviceID)]))
        source.close()
        let reopened = try SourceStore.open(at: url, device: DeviceID("phone"))
        #expect(try reopened.saveItemContent(content) == false)
        #expect(try reopened.itemContent(for: content.versionID) == nil)
        #expect(try reopened.redactedItemVersionIDs().contains(content.versionID))
        reopened.close()
    }

}
