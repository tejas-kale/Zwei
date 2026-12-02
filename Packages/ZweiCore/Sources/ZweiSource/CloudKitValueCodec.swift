#if canImport(CloudKit)
import CloudKit
import Foundation

/// Files must outlive a CKModifyRecordsOperation. The owning transport releases them only after its result.
public final class CloudKitAssetFiles: Sendable {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("zwei-assets-\(UUID())", isDirectory: true)
    public init() {}
    deinit { removeAll() }
    public func removeAll() { try? FileManager.default.removeItem(at: directory) }

    fileprivate func asset(_ bytes: Data) throws -> CKAsset {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(UUID().uuidString)
        try bytes.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return CKAsset(fileURL: file)
    }
}

/// The CloudKit value boundary shared by Source sync and CAS records (notes, leases and Workflow claims).
/// Private CKAssets are encrypted to iCloud Keychain material automatically; Apple forbids putting them in
/// encryptedValues. Separate asset field names also avoid changing an existing field's CloudKit schema type.
public enum CloudKitValueCodec {
    private static let assetSuffix = "Asset"
    public enum Failure: Error { case assetInPlainFields, missingAssetFile }

    public static func write(plain: [String: CloudValue], encrypted: [String: CloudValue],
                             to record: CKRecord, assets: CloudKitAssetFiles,
                             removingPlain: Set<String> = [], removingEncrypted: Set<String> = []) throws {
        for key in removingPlain { record[key] = nil }
        for key in removingEncrypted {
            record.encryptedValues[key] = nil
            record[key + assetSuffix] = nil
        }
        for (key, value) in plain {
            if case .asset = value { throw Failure.assetInPlainFields }
            record[key] = scalar(value)
        }
        for (key, value) in encrypted {
            switch value {
            case .asset(let bytes):
                record.encryptedValues[key] = nil
                record[key + assetSuffix] = try assets.asset(bytes)
            default:
                record[key + assetSuffix] = nil
                record.encryptedValues[key] = scalar(value)
            }
        }
    }

    public static func read(_ record: CKRecord) throws -> (plain: [String: CloudValue], encrypted: [String: CloudValue]) {
        var plain: [String: CloudValue] = [:]
        var encrypted: [String: CloudValue] = [:]
        let encryptedKeys = Set(record.encryptedValues.allKeys())
        for key in encryptedKeys { encrypted[key] = value(record.encryptedValues[key]) }
        for key in record.allKeys() where !encryptedKeys.contains(key) {
            if let asset = record[key] as? CKAsset, key.hasSuffix(assetSuffix) {
                guard let url = asset.fileURL else { throw Failure.missingAssetFile }
                encrypted[String(key.dropLast(assetSuffix.count))] = .asset(try Data(contentsOf: url))
            } else {
                plain[key] = value(record[key])
            }
        }
        return (plain, encrypted)
    }

    private static func scalar(_ value: CloudValue) -> (any CKRecordValueProtocol)? {
        switch value {
        case .string(let value): value as NSString
        case .int(let value): NSNumber(value: value)
        case .date(let value): value as NSDate
        case .data(let value): value as NSData
        case .asset: nil // Assets are handled by write(), and never enter a plain or encrypted scalar field.
        }
    }

    private static func value(_ raw: Any?) -> CloudValue? {
        switch raw {
        case let value as String: .string(value)
        case let value as Date: .date(value)
        case let value as Data: .data(value)
        case let value as NSNumber: .int(value.intValue)
        default: nil
        }
    }
}
#endif
