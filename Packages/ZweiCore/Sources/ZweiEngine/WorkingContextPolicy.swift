import Foundation
import PiDurableKit
import ZweiDomain
import ZweiMemory
import ZweiSource

/// Snapshot of the last request on this device's working conversation, used to detect whether the next Turn is cold.
public struct WorkingContextSnapshot: Codable, Hashable, Sendable {
    public var brain: Brain
    public var requestAt: Date
    public var inputTokens: Int
    public var cachedTokens: Int

    public init(brain: Brain, requestAt: Date, inputTokens: Int, cachedTokens: Int) {
        self.brain = brain
        self.requestAt = requestAt
        self.inputTokens = inputTokens
        self.cachedTokens = cachedTokens
    }
}

/// Why a Turn is cold and should compact before sending (§3.9).
public enum ColdReason: Hashable, Sendable {
    /// The Turn's Brain differs from the last request's Brain.
    case brainChanged(from: Brain, to: Brain)
    /// At least the configured cache-idle threshold has elapsed since the last request.
    case idle(elapsed: TimeInterval)
    /// The last response reported almost no cached tokens despite a cacheable input size.
    case lowCacheHit(cachedTokens: Int, totalInputTokens: Int)
}

/// Policy for working context growth, Core placement, cold detection and compaction (§3.7–3.9).
public struct WorkingContextPolicy: Sendable {
    /// Maximum context tokens and verbatim tail kept on compaction for one Brain.
    public struct Budget: Hashable, Sendable {
        public var maxTokens: Int
        public var keepRecentTokens: Int

        public init(maxTokens: Int, keepRecentTokens: Int) {
            self.maxTokens = maxTokens
            self.keepRecentTokens = keepRecentTokens
        }
    }

    /// Maximum context size while Gemini's implicit cache is warm (~128K tokens).
    public static let defaultWarmMaxTokens = 128_000
    /// Verbatim tail kept word for word on every compaction (~16K tokens).
    public static let defaultKeepRecentTokens = 16_000
    /// Default working-context budget for Gemini Brains (~128K max, ~16K verbatim tail).
    public static let defaultGeminiBudget = Budget(
        maxTokens: defaultWarmMaxTokens,
        keepRecentTokens: defaultKeepRecentTokens
    )
    /// Default working-context budget for the Private Brain on macOS (32K max, 8K verbatim tail).
    public static let macOSPrivateBudget = Budget(maxTokens: 32_000, keepRecentTokens: 8_000)
    /// Default working-context budget for the Private Brain on iOS (8K max, 2K verbatim tail).
    public static let iOSPrivateBudget = Budget(maxTokens: 8_000, keepRecentTokens: 2_000)
    /// The Private Brain's working-context budget on the Mac (32K) or the iPhone (8K), whose smaller model has a
    /// small context to spare.
    public static func privateBudget(macOS: Bool) -> Budget {
        macOS ? macOSPrivateBudget : iOSPrivateBudget
    }
    /// Default working-context budget for the Private Brain on the current platform.
    public static var defaultPrivateBudget: Budget {
        #if os(macOS)
            privateBudget(macOS: true)
        #else
            privateBudget(macOS: false)
        #endif
    }
    /// Default cache-idle threshold (~60 minutes).
    public static let defaultCacheIdleThreshold: TimeInterval = 60 * 60
    /// Minimum cached-token fraction before the last response counts as "almost no cached tokens" (10%).
    public static let defaultMinCachedTokenRatio: Double = 0.10
    /// Minimum total input tokens before low-cache-hit detection applies (Gemini's implicit cache minimum).
    public static let defaultMinTokensForCacheCheck: Int = 1_024

    public static func defaultBudgets(
        gemini: Budget = defaultGeminiBudget,
        private privateBudget: Budget = defaultPrivateBudget
    ) -> [Brain: Budget] {
        [
            .lite: gemini,
            .hydrogen: gemini,
            .neon: gemini,
            .private: privateBudget,
        ]
    }

    public var warmMaxTokens: Int
    public var keepRecentTokens: Int
    public var budgets: [Brain: Budget]
    public var cacheIdleThreshold: @Sendable () -> TimeInterval
    public var corePlacement: @Sendable () -> CorePlacement
    public var minCachedTokenRatio: Double
    public var minTokensForCacheCheck: Int

    public init(
        warmMaxTokens: Int = defaultWarmMaxTokens,
        keepRecentTokens: Int = defaultKeepRecentTokens,
        budgets: [Brain: Budget]? = nil,
        cacheIdleThreshold: @escaping @Sendable () -> TimeInterval = { defaultCacheIdleThreshold },
        corePlacement: @escaping @Sendable () -> CorePlacement = { .default },
        minCachedTokenRatio: Double = defaultMinCachedTokenRatio,
        minTokensForCacheCheck: Int = defaultMinTokensForCacheCheck
    ) {
        self.warmMaxTokens = warmMaxTokens
        self.keepRecentTokens = keepRecentTokens
        self.budgets =
            budgets
            ?? Self.defaultBudgets(
                gemini: Budget(maxTokens: warmMaxTokens, keepRecentTokens: keepRecentTokens)
            )
        self.cacheIdleThreshold = cacheIdleThreshold
        self.corePlacement = corePlacement
        self.minCachedTokenRatio = minCachedTokenRatio
        self.minTokensForCacheCheck = minTokensForCacheCheck
    }

    /// Returns the working-context budget (maximum tokens and verbatim tail) for `brain`.
    public func budget(for brain: Brain) -> Budget {
        if let configured = budgets[brain] {
            return configured
        }
        switch brain {
        case .lite, .hydrogen, .neon:
            return Budget(maxTokens: warmMaxTokens, keepRecentTokens: keepRecentTokens)
        case .private:
            return Self.defaultPrivateBudget
        }
    }

    /// Evaluates whether the next Turn on `currentBrain` at `now` is cold relative to `previous`.
    /// Returns `nil` when the cache is warm (or there is no previous request yet). The idle and cached-token rules are
    /// Gemini's: a Private Turn is cold only when the Brain changed (#98).
    public func evaluateCold(
        previous: WorkingContextSnapshot?,
        currentBrain: Brain,
        now: Date
    ) -> ColdReason? {
        guard let previous else { return nil }

        if previous.brain != currentBrain {
            return .brainChanged(from: previous.brain, to: currentBrain)
        }

        // Idle time and cached tokens describe Gemini's implicit cache. A local model keeps no such cache (and never
        // reports cached tokens), so a Private Turn is cold only on a Brain change; its own budget bounds its size.
        guard currentBrain.isGemini else { return nil }

        let elapsed = now.timeIntervalSince(previous.requestAt)
        let threshold = max(0, cacheIdleThreshold())
        if elapsed >= threshold {
            return .idle(elapsed: elapsed)
        }

        let totalInput = max(0, previous.inputTokens) + max(0, previous.cachedTokens)
        if totalInput >= minTokensForCacheCheck {
            let ratio = Double(max(0, previous.cachedTokens)) / Double(totalInput)
            if ratio < minCachedTokenRatio {
                return .lowCacheHit(cachedTokens: max(0, previous.cachedTokens), totalInputTokens: totalInput)
            }
        }

        return nil
    }
}

/// Writes the compaction summary by code inside PiDurableKit's `beforeCompact` hook (§3.9):
/// - Drops ONLY what the Writer's cursor has passed.
/// - Records the dropped date range and the Topic notes those entries fed.
/// - Re-appends the latest `.memoryUpdated` Source entry.
enum CompactionSummarizer {
    /// Key stored on kit `Entry.data` identifying the originating Source entry UUID.
    static let sourceIDKey = "zweiSourceID"
    /// Key stored on kit `Entry.data` recording the originating Source entry timestamp (seconds since 1970).
    static let writtenAtKey = "zweiWrittenAt"
    /// Key stored on kit `Entry.data` recording the originating Source entry kind.
    static let kindKey = "zweiKind"

    /// Builds the `CompactionDecision` for PiDurableKit's `beforeCompact` hook.
    static func beforeCompact(
        request: CompactionRequest,
        source: SourceStore,
        notes: any NoteStore,
        writerCursor: (@Sendable () async -> SourceEntryID?)?
    ) async -> CompactionDecision {
        // Without a Writer cursor, nothing has been processed by the Writer yet -> decline compaction.
        guard let cursorID = await writerCursor?(),
            let cursorEntry = try? source.entry(cursorID)
        else {
            return .decline
        }

        let resolved = resolveEntries(request.entries, in: source)
        var droppedEntries: [SourceEntry] = []
        var seenDroppedIDs: Set<SourceEntryID> = []
        var unpassedEntries: [PiDurableKit.Entry] = []

        for item in resolved {
            if item.kitEntry.kind == .compaction || item.kitEntry.kind == .system {
                continue
            }
            if let sourceEntry = item.sourceEntry {
                if sourceEntry.kind == .memoryUpdated {
                    // Always safe to drop old `.memoryUpdated` entries because the latest one is re-appended below.
                    continue
                }
                if isPassed(sourceEntry, by: cursorEntry) {
                    if seenDroppedIDs.insert(sourceEntry.id).inserted {
                        droppedEntries.append(sourceEntry)
                    }
                    // Include any replies, tool calls and Items belonging to this Turn for note-citation attribution.
                    if sourceEntry.kind == .message, let related = try? source.entries(targeting: sourceEntry.id) {
                        for rel in related where isPassed(rel, by: cursorEntry) {
                            if seenDroppedIDs.insert(rel.id).inserted {
                                droppedEntries.append(rel)
                            }
                            if rel.kind == .toolCall, let items = try? source.entries(targeting: rel.id) {
                                for itemEntry in items where isPassed(itemEntry, by: cursorEntry) {
                                    if seenDroppedIDs.insert(itemEntry.id).inserted {
                                        droppedEntries.append(itemEntry)
                                    }
                                }
                            }
                        }
                    }
                } else {
                    unpassedEntries.append(item.kitEntry)
                }
            } else {
                // Entry has no Source entry yet (for example an in-flight entry) -> never drop it.
                unpassedEntries.append(item.kitEntry)
            }
        }

        // If nothing passed by the Writer's cursor is in the dropped slice, decline compaction.
        guard !droppedEntries.isEmpty else {
            return .decline
        }

        let summary = formatSummary(
            droppedEntries: droppedEntries,
            unpassedEntries: unpassedEntries,
            source: source,
            notes: notes
        )
        return .summary(summary)
    }

    /// Computes how many recent tokens to keep so PiDurableKit's `selectCut` keeps BOTH `baseKeepRecentTokens`
    /// and every kit entry that has NOT yet been passed by `cursorEntry`.
    static func effectiveKeepRecentTokens(
        view: ContextView,
        baseKeepRecentTokens: Int,
        source: SourceStore,
        cursorEntry: SourceEntry
    ) -> Int {
        let resolved = resolveEntries(view.entries, in: source)
        guard let firstUnpassedIndex = resolved.firstIndex(where: { item in
            guard item.kitEntry.kind != .compaction && item.kitEntry.kind != .system else { return false }
            guard let sourceEntry = item.sourceEntry else { return true }
            if sourceEntry.kind == .memoryUpdated { return false }
            return !isPassed(sourceEntry, by: cursorEntry)
        }) else {
            return baseKeepRecentTokens
        }

        // Sum estimated tokens strictly AFTER `firstUnpassedIndex` to the end of the context.
        // PiDurableKit's `selectCut` stops at the first index `u` (walking backwards) where cumulative tokens `a >= e`.
        // Setting `e = tailAfterFirstUnpassed + 1` ensures `selectCut` never stops after `firstUnpassedIndex` and
        // always keeps `firstUnpassedIndex` (and everything after it) verbatim.
        var tailAfterFirstUnpassed = 0
        if firstUnpassedIndex + 1 < view.entries.count {
            for index in (firstUnpassedIndex + 1)..<view.entries.count {
                tailAfterFirstUnpassed += estimateTokens(for: view.entries[index])
            }
        }
        return max(baseKeepRecentTokens, tailAfterFirstUnpassed + 1)
    }

    static func estimateTokens(for entry: PiDurableKit.Entry) -> Int {
        if entry.kind == .system {
            let modelTokens = (entry.model.flatMap { try? JSONEncoder().encode($0) }.map { ($0.count + 3) / 4 }) ?? 0
            let dataTokens = (entry.data.flatMap { try? JSONEncoder().encode($0) }.map { ($0.count + 3) / 4 }) ?? 0
            // System entries (`pi.system`) also carry tool declarations counted by PiDurableKit's `selectCut`.
            return max(512, max(modelTokens, dataTokens) + 256)
        }
        if let messages = entry.model, !messages.isEmpty {
            var total = 0
            for message in messages {
                var chars = 0
                switch message {
                case .user(let user):
                    chars += user.text.count
                case .assistant(let assistant):
                    for block in assistant.content {
                        switch block {
                        case .text(let text): chars += text.count
                        case .thinking(let thinking, _): chars += thinking.count
                        case .toolCall(let call):
                            chars += call.name.count
                            if let encoded = try? JSONEncoder().encode(call.arguments) {
                                chars += encoded.count
                            }
                        case .image: chars += 4_800
                        case .other: chars += 64
                        }
                    }
                case .toolResult(let result):
                    chars += result.text.count
                default:
                    if let encoded = try? JSONEncoder().encode(message) {
                        chars += encoded.count
                    } else {
                        chars += 256
                    }
                }
                total += (chars + 3) / 4
            }
            return total
        }
        if let data = entry.data, let encoded = try? JSONEncoder().encode(data) {
            return max(1, (encoded.count + 3) / 4)
        }
        return 0
    }

    static func isPassed(_ entry: SourceEntry, by cursor: SourceEntry) -> Bool {
        entry.id == cursor.id || SourceEntry.ordered(entry, before: cursor)
    }

    // MARK: Internals

    private struct ResolvedEntry {
        let kitEntry: PiDurableKit.Entry
        let sourceEntry: SourceEntry?
    }

    /// Maps each kit entry to its Source entry, using `zweiSourceID` on `Entry.data` and inheriting the enclosing
    /// Turn's user entry for live assistant/tool entries produced by `conversation.submit`.
    private static func resolveEntries(
        _ kitEntries: [PiDurableKit.Entry],
        in source: SourceStore
    ) -> [ResolvedEntry] {
        var result: [ResolvedEntry] = []
        var activeTurnMessage: SourceEntry?

        for kitEntry in kitEntries {
            if kitEntry.kind == .compaction || kitEntry.kind == .system {
                result.append(ResolvedEntry(kitEntry: kitEntry, sourceEntry: nil))
                continue
            }

            if let rawID = kitEntry.data?[sourceIDKey]?.stringValue,
                let uuid = UUID(uuidString: rawID),
                let sourceEntry = try? source.entry(SourceEntryID(uuid))
            {
                if sourceEntry.kind == .message {
                    activeTurnMessage = sourceEntry
                }
                result.append(ResolvedEntry(kitEntry: kitEntry, sourceEntry: sourceEntry))
                continue
            }

            // Live assistant / tool entries emitted during a Turn belong to `activeTurnMessage`.
            if let turnMessage = activeTurnMessage {
                let turnReply = (try? source.entries(targeting: turnMessage.id))?.last(where: { $0.kind == .reply })
                result.append(ResolvedEntry(kitEntry: kitEntry, sourceEntry: turnReply ?? turnMessage))
            } else {
                result.append(ResolvedEntry(kitEntry: kitEntry, sourceEntry: nil))
            }
        }
        return result
    }

    private static func formatSummary(
        droppedEntries: [SourceEntry],
        unpassedEntries: [PiDurableKit.Entry],
        source: SourceStore,
        notes: any NoteStore
    ) -> String {
        var sections: [String] = []

        // 1. Dropped date range
        let sorted = droppedEntries.sorted(by: SourceEntry.ordered(_:before:))
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withInternetDateTime]
        let dateRange: String
        if let first = sorted.first?.writtenAt, let last = sorted.last?.writtenAt {
            if first == last {
                dateRange = dateFormatter.string(from: first)
            } else {
                dateRange = "\(dateFormatter.string(from: first)) to \(dateFormatter.string(from: last))"
            }
        } else {
            dateRange = "unknown range"
        }

        // 2. Topic notes those dropped entries fed (via LinksView citations)
        let links = (try? LinksView.rebuild(from: notes)) ?? LinksView()
        var fedNotes: [String] = []
        var seenNotes: Set<String> = []
        for entry in sorted {
            for title in links.notesCiting(entry.id) {
                if seenNotes.insert(title).inserted {
                    fedNotes.append(title)
                }
            }
        }
        fedNotes.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

        var headerLines = [
            "[Compacted earlier Chat context]",
            "Dropped range: \(dateRange) (\(sorted.count) entries)",
        ]
        if !fedNotes.isEmpty {
            headerLines.append("Topic notes fed by dropped entries: \(fedNotes.joined(separator: ", "))")
        } else {
            headerLines.append("Topic notes fed by dropped entries: none")
        }
        sections.append(headerLines.joined(separator: "\n"))

        // 3. Re-append the latest `.memoryUpdated` entry if one exists.
        if let latestUpdate = (try? source.entries(after: nil))?.last(where: { $0.kind == .memoryUpdated && !$0.isForgotten }) {
            sections.append("[Memory updated]\n\(latestUpdate.text)")
        }

        // 4. Safety net: if automatic threshold compaction ever cut across unpassed entries, preserve them verbatim.
        if !unpassedEntries.isEmpty {
            let preserved = unpassedEntries.compactMap { entry -> String? in
                guard let messages = entry.model else { return nil }
                let texts = messages.compactMap { message -> String? in
                    switch message {
                    case .user(let u): return "User: \(u.text)"
                    case .assistant(let a): return "Assistant: \(a.text)"
                    case .toolResult(let r): return "Tool: \(r.text)"
                    default: return nil
                    }
                }
                return texts.isEmpty ? nil : texts.joined(separator: "\n")
            }
            if !preserved.isEmpty {
                sections.append("[Unprocessed context kept verbatim]\n" + preserved.joined(separator: "\n"))
            }
        }

        return sections.joined(separator: "\n\n")
    }
}
