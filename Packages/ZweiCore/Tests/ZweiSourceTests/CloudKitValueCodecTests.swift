#if canImport(CloudKit)
import CloudKit
import Foundation
import Testing
import ZweiSource

/// The platform value boundary uses real CKRecords without creating a container or accessing an account.
@Suite struct CloudKitValueCodecTests {
    @Test func privateAssetsRoundTripOutsideEncryptedScalarFieldsAndStayAliveUntilTheOperationEnds() throws {
        let record = CKRecord(recordType: "ItemContent", recordID: CKRecord.ID(recordName: "body"))
        let files = CloudKitAssetFiles()
        let text = Data(String(repeating: "Private body ", count: 10_000).utf8)
        try CloudKitValueCodec.write(plain: [:], encrypted: ["payload": .encryptedBytes(text)], to: record, assets: files)
        #expect(record.encryptedValues["payload"] == nil)
        let asset = try #require(record["payloadAsset"] as? CKAsset)
        let url = try #require(asset.fileURL)
        #expect(FileManager.default.fileExists(atPath: url.path))
        let decoded = try CloudKitValueCodec.read(record)
        #expect(decoded.plain.isEmpty)
        #expect(decoded.encrypted["payload"] == .asset(text))
        // A later smaller version changes storage, without changing either field's CloudKit schema type.
        try CloudKitValueCodec.write(plain: [:], encrypted: ["payload": .encryptedBytes(Data("Small private body".utf8))], to: record, assets: files)
        #expect(record["payloadAsset"] == nil)
        #expect(record.encryptedValues["payload"] as? Data == Data("Small private body".utf8))
        try CloudKitValueCodec.write(plain: [:], encrypted: [:], to: record, assets: files, removingEncrypted: ["payload"])
        #expect(try CloudKitValueCodec.read(record).encrypted.isEmpty)
        #expect(record["payloadAsset"] == nil)
        files.removeAll()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func anAssetCannotBeWrittenAsPlainMetadata() throws {
        let record = CKRecord(recordType: "ItemContent")
        let files = CloudKitAssetFiles()
        #expect(throws: CloudKitValueCodec.Failure.self) {
            try CloudKitValueCodec.write(plain: ["title": .asset(Data("Private".utf8))], encrypted: [:], to: record, assets: files)
        }
        #expect(record.allKeys().isEmpty)
    }
}
#endif
