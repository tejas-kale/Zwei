import Foundation
import ZweiDomain
import ZweiSource

/// Why a Writer run was triggered.
public enum WriterTriggerReason: Hashable, Sendable {
    /// At least `entryThreshold` (default 20) new Source entries arrived since the cursor.
    case entryThreshold(count: Int)
    /// At least `quietInterval` (default 10 minutes) elapsed since the newest unprocessed Source entry.
    case quietPeriod(elapsed: TimeInterval)
    /// Explicitly triggered before context compaction.
    case beforeCompaction
    /// Triggered by the iPhone `BGProcessingTask` after leaving the app.
    case backgroundTask
    /// Explicitly triggered by caller or test.
    case manual
}

/// Decides when the Writer should run: after ~10 minutes of quiet or ~20 new Source entries, whichever comes first.
public struct WriterTriggerPolicy: Hashable, Sendable {
    /// Quiet period before the Writer runs (default: 10 minutes).
    public static let defaultQuietInterval: TimeInterval = 10 * 60
    /// Number of unprocessed Source entries that triggers a Writer run immediately (default: 20).
    public static let defaultEntryThreshold: Int = 20

    public var quietInterval: TimeInterval
    public var entryThreshold: Int

    public init(
        quietInterval: TimeInterval = defaultQuietInterval,
        entryThreshold: Int = defaultEntryThreshold
    ) {
        self.quietInterval = quietInterval
        self.entryThreshold = entryThreshold
    }

    /// Evaluates unprocessed Source entries against the quiet-period and entry-count thresholds.
    ///
    /// Ignores `.memoryUpdated` entries so a completed Writer run never re-triggers itself.
    public func evaluate(unprocessedEntries: [SourceEntry], now: Date) -> WriterTriggerReason? {
        let relevant = unprocessedEntries.filter { $0.kind != .memoryUpdated }
        guard !relevant.isEmpty else { return nil }

        if relevant.count >= entryThreshold {
            return .entryThreshold(count: relevant.count)
        }
        if let newest = relevant.last {
            let elapsed = now.timeIntervalSince(newest.writtenAt)
            if elapsed >= quietInterval {
                return .quietPeriod(elapsed: elapsed)
            }
        }
        return nil
    }
}

/// Persistent Writer health and status shown at the foot of the Library screen (§2.7).
///
/// After 3 failures in a row, ``formatted(dateFormatter:)`` reads
/// `"Memory last updated …, failing: <reason>"`.
public struct WriterStatus: Hashable, Codable, Sendable {
    /// Number of consecutive failures before the status surfaces the failing reason.
    public static let failureDisplayThreshold = 3
    private static let storageKey = "memory.writer.status"

    public var lastUpdatedAt: Date?
    public var consecutiveFailures: Int
    public var lastFailureReason: String?

    public init(
        lastUpdatedAt: Date? = nil,
        consecutiveFailures: Int = 0,
        lastFailureReason: String? = nil
    ) {
        self.lastUpdatedAt = lastUpdatedAt
        self.consecutiveFailures = consecutiveFailures
        self.lastFailureReason = lastFailureReason
    }

    /// Whether the Writer has hit the consecutive-failure threshold (3 in a row).
    public var isFailing: Bool {
        consecutiveFailures >= Self.failureDisplayThreshold
    }

    /// Records a successful Writer run, clearing any prior failure streak.
    public mutating func recordSuccess(at date: Date) {
        lastUpdatedAt = date
        consecutiveFailures = 0
        lastFailureReason = nil
    }

    /// Records a failed Writer run without changing ``lastUpdatedAt``.
    public mutating func recordFailure(reason: String) {
        consecutiveFailures += 1
        lastFailureReason = reason
    }

    /// Formats the status string for the Library screen.
    public func formatted(dateFormatter: ((Date) -> String)? = nil) -> String {
        let updatedText: String
        if let lastUpdatedAt {
            updatedText = dateFormatter?(lastUpdatedAt) ?? Self.defaultDateText(lastUpdatedAt)
        } else {
            updatedText = "never"
        }

        if isFailing {
            let reason = (lastFailureReason?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                $0.isEmpty ? nil : $0
            } ?? "unknown error"
            return "Memory last updated \(updatedText), failing: \(reason)"
        }
        if lastUpdatedAt != nil {
            return "Memory last updated \(updatedText)"
        }
        return "Memory not yet updated"
    }

    private static func defaultDateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    /// Loads persisted status from `source`'s per-device local values.
    public static func load(from source: SourceStore) -> WriterStatus {
        guard let data = try? source.localValue(for: storageKey),
            let decoded = try? JSONDecoder().decode(WriterStatus.self, from: data)
        else {
            return WriterStatus()
        }
        return decoded
    }

    /// Persists status to `source`'s per-device local values.
    public func save(to source: SourceStore) {
        if let data = try? JSONEncoder().encode(self) {
            try? source.setLocalValue(data, for: Self.storageKey)
        }
    }
}
