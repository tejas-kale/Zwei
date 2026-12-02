import Foundation
import Testing
import ZweiDomain
import ZweiSource

@Suite struct ItemStorageTests {
    func store(at url: URL? = nil) throws -> SourceStore {
        try SourceStore.open(at: url, device: DeviceID("mac"))
    }

    @Test func fullTextIsStoredOncePerVersionAndSharedAcrossEntries() throws {
        let source = try store()
        let content = ItemContent.make(
            service: .gmail,
            serviceID: "msg-1",
            fullText: "Full body of the email with unique word xylophone."
        )

        #expect(try source.saveItemContent(content) == true)
        #expect(try source.saveItemContent(content) == false)

        let call1 = try source.append(NewEntry(
            kind: .toolCall, text: "gmail_read_message",
            toolCall: ToolCallPayload(toolName: "gmail_read_message", arguments: ["message_id": "msg-1"])))
        let call2 = try source.append(NewEntry(
            kind: .toolCall, text: "gmail_read_message",
            toolCall: ToolCallPayload(toolName: "gmail_read_message", arguments: ["message_id": "msg-1"])))

        let payload = ItemPayload(
            service: .gmail, kind: .email, serviceID: "msg-1", versionID: content.versionID,
            title: "Hello", preview: "Full body...", fullTextBytes: content.byteCount)
        let item1 = try source.append(NewEntry(kind: .item, target: call1.id, text: "Hello", item: payload))
        let item2 = try source.append(NewEntry(kind: .item, target: call2.id, text: "Hello", item: payload))

        #expect(item1.item?.versionID == content.versionID)
        #expect(item2.item?.versionID == content.versionID)
        #expect(try source.itemContent(for: content.versionID) == content)
        #expect(try source.itemContents(service: .gmail, serviceID: "msg-1") == [content])
    }

    @Test func editedItemGetsSecondVersionWhileKeepingEarlierVersion() throws {
        let source = try store()
        let v1 = ItemContent.make(service: .github, serviceID: "owner/repo#42", fullText: "Initial PR description")
        let v2 = ItemContent.make(service: .github, serviceID: "owner/repo#42", fullText: "Initial PR description\n\nNew comment")

        #expect(try source.saveItemContent(v1) == true)
        #expect(try source.saveItemContent(v2) == true)

        let versions = try source.itemContents(service: .github, serviceID: "owner/repo#42")
        #expect(Set(versions) == [v1, v2])
    }

    @Test func searchFindsItemEntriesByWordsOnlyInFullText() throws {
        let source = try store()
        let content = ItemContent.make(
            service: .gmail,
            serviceID: "msg-deep",
            fullText: "Intro line.\n\nDeep in the contract it mentions the chrysalis clause."
        )
        try source.saveItemContent(content)

        let call = try source.append(NewEntry(
            kind: .toolCall, text: "gmail_read_message",
            toolCall: ToolCallPayload(toolName: "gmail_read_message")))
        let item = try source.append(NewEntry(
            kind: .item,
            target: call.id,
            text: "Contract email",
            item: ItemPayload(
                service: .gmail, kind: .email, serviceID: "msg-deep", versionID: content.versionID,
                title: "Contract email", preview: "Intro line.", fullTextBytes: content.byteCount)))

        let matches = try source.search("chrysalis", limit: 10)
        #expect(matches.map(\.id) == [item.id])
    }

    @Test func largeItemContentExposesAssetDataAndPersistsAcrossReopen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zwei-items-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Zwei.sqlite")

        let largeText = String(repeating: "A very long PR diff line.\n", count: 4_000) // ~104 KB > 64 KB threshold
        let content = ItemContent.make(service: .github, serviceID: "tejas-kale/Zwei#53", fullText: largeText)
        #expect(content.syncsAsCloudKitAsset)

        var source: SourceStore? = try store(at: url)
        try source?.saveItemContent(content)
        source?.close()
        source = nil

        let reopened = try store(at: url)
        defer { reopened.close() }
        let loaded = try reopened.itemContent(for: content.versionID)
        #expect(loaded == content)
        #expect(loaded?.syncsAsCloudKitAsset == true)
        #expect(try reopened.assetData(for: content.versionID) == Data(content.text.utf8))
    }
}
