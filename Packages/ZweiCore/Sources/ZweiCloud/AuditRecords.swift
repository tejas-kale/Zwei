import Foundation
import ZweiDomain

/// How ``AuditRecord`` values map to CloudKit records: one `AuditRecord` record per model call, named by its UUID.
///
/// Every field is content-free metadata (timestamp, tier, kind, model, provider, zero-retention flag, token counts and
/// outcome). There are deliberately no content or encrypted fields.
public enum AuditRecords {
    public static let recordType = "AuditRecord"

    public static func id(of record: AuditRecord) -> CloudRecordID {
        CloudRecordID(type: recordType, name: record.id.uuidString)
    }

    public static func cloudRecord(for record: AuditRecord) -> CloudRecord {
        var cloud = CloudRecord(id: id(of: record))
        cloud[plain: .timestamp] = .date(record.time)
        cloud[plain: .tier] = .string(record.tier.name)
        cloud[plain: .kind] = .string(record.kind.rawValue)
        cloud[plain: .modelProvider] = .string(record.model.provider)
        cloud[plain: .modelName] = .string(record.model.model)
        cloud[plain: .zeroRetention] = .int(record.zeroRetention ? 1 : 0)
        cloud[plain: .inputTokens] = .int(record.tokensIn)
        cloud[plain: .outputTokens] = .int(record.tokensOut)
        cloud[plain: .succeeded] = .int(record.succeeded ? 1 : 0)
        return cloud
    }

    public static func auditRecord(from cloud: CloudRecord) -> AuditRecord? {
        guard cloud.id.type == recordType,
            let id = UUID(uuidString: cloud.id.name),
            let time = cloud[plain: .timestamp]?.date,
            let tierName = cloud[plain: .tier]?.string,
            let tier = Tier.allCases.first(where: { $0.name == tierName }),
            let kindRaw = cloud[plain: .kind]?.string,
            let kind = ModelCallKind(rawValue: kindRaw),
            let provider = cloud[plain: .modelProvider]?.string,
            let modelName = cloud[plain: .modelName]?.string,
            let zeroRetention = cloud[plain: .zeroRetention]?.int,
            let tokensIn = cloud[plain: .inputTokens]?.int,
            let tokensOut = cloud[plain: .outputTokens]?.int,
            let succeeded = cloud[plain: .succeeded]?.int
        else { return nil }
        return AuditRecord(
            id: id,
            time: time,
            tier: tier,
            kind: kind,
            model: ModelID(provider: provider, model: modelName),
            zeroRetention: zeroRetention != 0,
            tokensIn: tokensIn,
            tokensOut: tokensOut,
            succeeded: succeeded != 0)
    }
}
