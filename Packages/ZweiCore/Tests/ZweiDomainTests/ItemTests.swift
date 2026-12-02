import Foundation
import Testing
import ZweiDomain

@Suite struct ItemTests {
    @Test func itemContentDeduplicatesVersionIDByServiceAndText() {
        let a = ItemContent.make(service: .gmail, serviceID: "msg-1", fullText: "Hello world")
        let b = ItemContent.make(service: .gmail, serviceID: "msg-1", fullText: "Hello world")
        let edited = ItemContent.make(service: .gmail, serviceID: "msg-1", fullText: "Hello world (edited)")
        let other = ItemContent.make(service: .gmail, serviceID: "msg-2", fullText: "Hello world")

        #expect(a.versionID == b.versionID)
        #expect(a.versionID != edited.versionID)
        #expect(a.versionID != other.versionID)
        #expect(!a.isTruncated)
        #expect(a.text == "Hello world")
        #expect(a.byteCount == "Hello world".utf8.count)
        #expect(!a.syncsAsCloudKitAsset)
    }

    @Test func itemContentCutsOver256KBWithMarkerAndFlagsCloudKitAsset() {
        // Multi-byte emoji mixed with ASCII to verify UTF-8 boundary safety.
        let chunk = String(repeating: "a", count: 1000) + "🙂\n"
        let huge = String(repeating: chunk, count: 300) // > 300 KB
        let url = URL(string: "https://github.com/tejas-kale/Zwei/pull/53")!

        let content = ItemContent.make(service: .github, serviceID: "tejas-kale/Zwei#53", fullText: huge, url: url)

        #expect(content.isTruncated)
        #expect(content.byteCount <= ItemContent.maxBytes)
        #expect(content.text.utf8.count == content.byteCount)
        #expect(content.text.contains("Cut at 256 KB"))
        #expect(content.text.contains(url.absoluteString))
        #expect(content.syncsAsCloudKitAsset)
    }

    @Test func itemContentOverAssetThresholdSyncsAsCloudKitAsset() {
        let small = ItemContent.make(
            service: .gmail, serviceID: "m1",
            fullText: String(repeating: "x", count: ItemContent.cloudKitAssetThresholdBytes))
        let large = ItemContent.make(
            service: .gmail, serviceID: "m2",
            fullText: String(repeating: "x", count: ItemContent.cloudKitAssetThresholdBytes + 1))

        #expect(!small.syncsAsCloudKitAsset)
        #expect(large.syncsAsCloudKitAsset)
        #expect(!large.isTruncated)
    }

    @Test func itemPagingSplitsIntoApproximate8KTokenPages() {
        // ~8K tokens is ~32,000 characters by default.
        #expect(ItemPaging.defaultPageSizeChars == 32_000)

        let text = String(repeating: "line of text here\n", count: 4_000) // 72,000 chars -> 3 pages
        let page1 = ItemPaging.page(text, number: 1)
        let page2 = ItemPaging.page(text, number: 2)
        let page3 = ItemPaging.page(text, number: 3)

        #expect(page1 != nil)
        #expect(page2 != nil)
        #expect(page3 != nil)
        #expect(page1?.totalPages == 3)
        #expect(page1?.pageNumber == 1)
        #expect(page2?.pageNumber == 2)
        #expect(page3?.pageNumber == 3)
        #expect(ItemPaging.page(text, number: 4) == nil)
        #expect(ItemPaging.page(text, number: 0) == nil)
        #expect((page1!.text + page2!.text + page3!.text) == text)
    }

    @Test func sourceEntryCodableRoundTripsItemAndToleratesLegacyEntries() throws {
        let version = ItemVersionID("gmail:msg-1:abc")
        let item = ItemPayload(
            service: .gmail,
            kind: .email,
            serviceID: "msg-1",
            versionID: version,
            title: "Rent notice",
            subtitle: "Landlord · 12 May",
            details: [ItemDetail(label: "From", value: "Landlord <landlord@example.com>")],
            preview: "Your rent will increase.",
            url: URL(string: "https://mail.google.com/mail/u/0/#all/msg-1"),
            attachments: [
                ItemAttachment(name: "notice.pdf", mimeType: "application/pdf", sizeBytes: 12_345, reference: "att-1")
            ],
            isTruncated: false,
            fullTextBytes: 120
        )
        let entry = SourceEntry(
            kind: .item,
            writtenAt: Date(timeIntervalSince1970: 1_800_000_000),
            device: DeviceID("mac"),
            target: EntryID(),
            text: "Rent notice",
            item: item
        )

        let data = try JSONEncoder().encode(entry)
        let decoded = try JSONDecoder().decode(SourceEntry.self, from: data)
        #expect(decoded == entry)
        #expect(decoded.item?.attachments.first?.name == "notice.pdf")

        // A legacy JSON entry without `toolCall` or `item` keys still decodes cleanly.
        let legacyJSON = """
            {
              "id": {"rawValue": "\(UUID().uuidString)"},
              "kind": "message",
              "writtenAt": 1800000000,
              "device": {"rawValue": "iphone"},
              "text": "Hello",
              "toolResults": [],
              "citations": []
            }
            """
        let legacy = try JSONDecoder().decode(SourceEntry.self, from: Data(legacyJSON.utf8))
        #expect(legacy.kind == .message)
        #expect(legacy.toolCall == nil)
        #expect(legacy.item == nil)
    }
}
