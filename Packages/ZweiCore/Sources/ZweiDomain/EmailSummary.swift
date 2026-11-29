import CryptoKit
import Foundation

/// Which Apple model may summarise an email on the summary comparison screen.
///
/// OpenRouter is deliberately absent so the type system prevents email summaries from ever reaching it.
public enum SummaryTarget: String, Codable, Sendable, Hashable, CaseIterable, Identifiable {
    case onDevice
    case privateCloudCompute

    public var id: String { rawValue }

    public var model: ModelID {
        switch self {
        case .onDevice: .appleOnDevice
        case .privateCloudCompute: .applePrivateCloudCompute
        }
    }

    public var displayName: String {
        switch self {
        case .onDevice: "On-device"
        case .privateCloudCompute: "Private Cloud Compute"
        }
    }
}

/// The outcome of a single email summarisation attempt (without any summary text).
public enum SummaryOutcomeKind: String, Codable, Sendable, Hashable {
    case summarised
    case tooLongForContext
    case failed
}

/// The full status of an in-memory email summary result (for display on the comparison screen, never persisted).
public enum EmailSummaryStatus: Hashable, Sendable {
    case summarised(String)
    case tooLongForContext
    case failed(String)

    public var outcomeKind: SummaryOutcomeKind {
        switch self {
        case .summarised: .summarised
        case .tooLongForContext: .tooLongForContext
        case .failed: .failed
        }
    }
}

/// The result of summarising one email on one Apple model. Kept in memory for the comparison UI, never written to
/// the rating store or audit log.
public struct EmailSummaryResult: Hashable, Sendable {
    public var target: SummaryTarget
    public var model: ModelID
    public var status: EmailSummaryStatus
    public var durationMs: Int
    public var estimatedInputTokens: Int

    public init(
        target: SummaryTarget,
        model: ModelID? = nil,
        status: EmailSummaryStatus,
        durationMs: Int,
        estimatedInputTokens: Int = 0
    ) {
        self.target = target
        self.model = model ?? target.model
        self.status = status
        self.durationMs = max(0, durationMs)
        self.estimatedInputTokens = max(0, estimatedInputTokens)
    }
}

/// Side-by-side summary results for one email across both Apple models.
public struct EmailSummaryComparison: Hashable, Sendable {
    public var onDevice: EmailSummaryResult
    public var privateCloudCompute: EmailSummaryResult

    public init(onDevice: EmailSummaryResult, privateCloudCompute: EmailSummaryResult) {
        self.onDevice = onDevice
        self.privateCloudCompute = privateCloudCompute
    }
}

/// The owner's quality rating for one email summary.
public enum SummaryRatingValue: String, Codable, Sendable, Hashable, CaseIterable {
    case good
    case missingDetail
    case wrong

    public var displayName: String {
        switch self {
        case .good: "Good"
        case .missingDetail: "Missing detail"
        case .wrong: "Wrong"
        }
    }
}

/// One local rating record for an email summary comparison.
///
/// Deliberately holds no email content (no subject, sender, body, summary text or raw Gmail message id):
/// `emailHash` is a one-way SHA-256 digest of the message id so ratings for the same email can be grouped
/// without storing content.
public struct SummaryRatingRecord: Hashable, Codable, Sendable, Identifiable {
    public let id: UUID
    /// Opaque SHA-256 hex digest of the email's message id.
    public var emailHash: String
    public var target: SummaryTarget
    public var model: ModelID
    public var outcome: SummaryOutcomeKind
    public var rating: SummaryRatingValue?
    public var note: String?
    public var durationMs: Int
    public var timestamp: Date

    public init(
        id: UUID = UUID(),
        emailHash: String,
        target: SummaryTarget,
        model: ModelID? = nil,
        outcome: SummaryOutcomeKind = .summarised,
        rating: SummaryRatingValue?,
        note: String? = nil,
        durationMs: Int,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.emailHash = emailHash
        self.target = target
        self.model = model ?? target.model
        self.outcome = outcome
        self.rating = rating
        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.note = (trimmedNote?.isEmpty == false) ? trimmedNote : nil
        self.durationMs = max(0, durationMs)
        self.timestamp = timestamp
    }

    public init(
        id: UUID = UUID(),
        emailID: String,
        target: SummaryTarget,
        model: ModelID? = nil,
        outcome: SummaryOutcomeKind = .summarised,
        rating: SummaryRatingValue?,
        note: String? = nil,
        durationMs: Int,
        timestamp: Date = Date()
    ) {
        self.init(
            id: id,
            emailHash: Self.hash(emailID: emailID),
            target: target,
            model: model,
            outcome: outcome,
            rating: rating,
            note: note,
            durationMs: durationMs,
            timestamp: timestamp
        )
    }

    /// Produces a stable, opaque, content-free identifier for a Gmail message id.
    public static func hash(emailID: String) -> String {
        let digest = SHA256.hash(data: Data(emailID.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Local-only persistence for email summary ratings.
public protocol SummaryRatingStore: Sendable {
    func append(_ record: SummaryRatingRecord) async throws
    /// Every rating record, oldest first.
    func records() async throws -> [SummaryRatingRecord]
}

/// An in-memory rating store for tests and previews.
public actor InMemorySummaryRatingStore: SummaryRatingStore {
    private var stored: [SummaryRatingRecord]

    public init(_ records: [SummaryRatingRecord] = []) { stored = records }

    public func append(_ record: SummaryRatingRecord) { stored.append(record) }
    public func records() -> [SummaryRatingRecord] { stored }
}

/// A local JSON-lines rating store on disk: one content-free record per line, appended.
public actor JSONLinesSummaryRatingStore: SummaryRatingStore {
    private let file: URL
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    public init(file: URL) { self.file = file }

    public func append(_ record: SummaryRatingRecord) throws {
        let line = try encoder.encode(record) + Data("\n".utf8)
        if !FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
    }

    public func records() throws -> [SummaryRatingRecord] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let decoder = JSONDecoder()
        return try Data(contentsOf: file).split(separator: UInt8(ascii: "\n")).map {
            try decoder.decode(SummaryRatingRecord.self, from: Data($0))
        }
    }
}

/// Running tally of summary ratings and timings for one model target.
public struct ModelSummaryTally: Hashable, Codable, Sendable {
    public var target: SummaryTarget
    public var goodCount: Int
    public var missingDetailCount: Int
    public var wrongCount: Int
    public var tooLongCount: Int
    public var totalRated: Int
    /// Median summarisation time in milliseconds across `.summarised` records; `nil` when none exist.
    public var medianDurationMs: Double?

    public init(
        target: SummaryTarget,
        goodCount: Int = 0,
        missingDetailCount: Int = 0,
        wrongCount: Int = 0,
        tooLongCount: Int = 0,
        medianDurationMs: Double? = nil
    ) {
        self.target = target
        self.goodCount = goodCount
        self.missingDetailCount = missingDetailCount
        self.wrongCount = wrongCount
        self.tooLongCount = tooLongCount
        self.totalRated = goodCount + missingDetailCount + wrongCount
        self.medianDurationMs = medianDurationMs
    }
}

/// Running tally across both summary targets (on-device and Private Cloud Compute).
public struct SummaryTally: Hashable, Codable, Sendable {
    public var onDevice: ModelSummaryTally
    public var privateCloudCompute: ModelSummaryTally

    public init(onDevice: ModelSummaryTally, privateCloudCompute: ModelSummaryTally) {
        self.onDevice = onDevice
        self.privateCloudCompute = privateCloudCompute
    }

    public subscript(_ target: SummaryTarget) -> ModelSummaryTally {
        switch target {
        case .onDevice: onDevice
        case .privateCloudCompute: privateCloudCompute
        }
    }

    public static func compute(from records: [SummaryRatingRecord]) -> SummaryTally {
        SummaryTally(
            onDevice: computeModel(for: .onDevice, from: records),
            privateCloudCompute: computeModel(for: .privateCloudCompute, from: records)
        )
    }

    private static func computeModel(for target: SummaryTarget, from records: [SummaryRatingRecord]) -> ModelSummaryTally {
        let matching = records.filter { $0.target == target }
        var good = 0
        var missingDetail = 0
        var wrong = 0
        var tooLong = 0
        var summarisedDurations: [Int] = []

        for record in matching {
            switch record.rating {
            case .good: good += 1
            case .missingDetail: missingDetail += 1
            case .wrong: wrong += 1
            case nil: break
            }
            if record.outcome == .tooLongForContext {
                tooLong += 1
            } else if record.outcome == .summarised {
                summarisedDurations.append(record.durationMs)
            }
        }

        return ModelSummaryTally(
            target: target,
            goodCount: good,
            missingDetailCount: missingDetail,
            wrongCount: wrong,
            tooLongCount: tooLong,
            medianDurationMs: median(of: summarisedDurations)
        )
    }

    private static func median(of values: [Int]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return Double(sorted[mid - 1] + sorted[mid]) / 2.0
        }
        return Double(sorted[mid])
    }
}

/// Exports summary ratings and timings as content-free JSON for external analysis.
public enum SummaryRatingExporter {
    public struct Payload: Codable, Sendable, Hashable {
        public var exportedAt: Date
        public var tally: SummaryTally
        public var ratings: [SummaryRatingRecord]

        public init(exportedAt: Date, tally: SummaryTally, ratings: [SummaryRatingRecord]) {
            self.exportedAt = exportedAt
            self.tally = tally
            self.ratings = ratings
        }
    }

    public static func exportJSON(records: [SummaryRatingRecord], exportedAt: Date = Date()) throws -> Data {
        let payload = Payload(
            exportedAt: exportedAt,
            tally: SummaryTally.compute(from: records),
            ratings: records
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(payload)
    }
}
