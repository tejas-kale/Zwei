import Foundation
import Testing
import ZweiDomain

@Suite struct AuditLogTests {
    static func record(_ tier: Tier, _ model: ModelID, at seconds: TimeInterval = 0) -> AuditRecord {
        AuditRecord(
            time: Date(timeIntervalSince1970: 1_800_000_000 + seconds), tier: tier, kind: .chat, model: model,
            zeroRetention: true, tokensIn: 10, tokensOut: 5, succeeded: true)
    }

    @Test func aFileLogKeepsRecordsAcrossInstances() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("audit-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        let first = Self.record(.p1, .appleOnDevice)
        let second = Self.record(.p0, .openRouter("openai/gpt-5"), at: 1)

        let log = JSONLinesAuditLog(file: file)
        try await log.append(first)
        try await log.append(second)

        #expect(try await JSONLinesAuditLog(file: file).records() == [first, second])
    }

    @Test func anEmptyFileLogHasNoRecords() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("audit-\(UUID().uuidString).jsonl")
        #expect(try await JSONLinesAuditLog(file: file).records().isEmpty)
    }

    @Test func recordsFilterByTierAndProvider() {
        let records = [
            Self.record(.p0, .openRouter("openai/gpt-5")),
            Self.record(.p1, .applePrivateCloudCompute),
            Self.record(.p1, .openRouter("anthropic/claude-sonnet-4.5")),
            Self.record(.p2, .appleOnDevice),
        ]

        #expect(AuditFilter().apply(to: records) == records)
        #expect(AuditFilter(tier: .p1).apply(to: records) == [records[1], records[2]])
        #expect(AuditFilter(provider: ModelID.openRouterProvider).apply(to: records) == [records[0], records[2]])
        #expect(AuditFilter(tier: .p1, provider: "apple").apply(to: records) == [records[1]])
        #expect(AuditFilter.providers(in: records) == ["apple", ModelID.openRouterProvider])
    }
}
