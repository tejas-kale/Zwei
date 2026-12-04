import Foundation
import PiDurableKit
import ZweiDomain
import ZweiSource

/// The kit conversation as this device's scratch copy of Source (ADR 0002).
extension TurnRunner {
    /// Where the kit conversation stands against Source, kept in Source's per-device values.
    struct WorkingState: Codable, Hashable {
        /// The kit conversation id.
        var conversation: Int
        /// The last Source entry (in Source order) the conversation holds everything up to.
        var fedThrough: SourceEntryID?
        /// ``SourceStore/reorderCount`` when it was last fed. A change means an entry landed before ones it holds.
        var reorderCount: Int
        /// Snapshot of the last completed request on this conversation, for cold-cache detection.
        var lastRequest: WorkingContextSnapshot?
    }

    static let workingStateKey = "engine.workingState"

    func loadWorkingState() -> WorkingState? {
        guard let data = try? source.localValue(for: Self.workingStateKey) else { return nil }
        return try? JSONDecoder().decode(WorkingState.self, from: data)
    }

    private func saveWorkingState(_ state: WorkingState?) {
        try? source.setLocalValue(state.flatMap { try? JSONEncoder().encode($0) }, for: Self.workingStateKey)
    }

    func prepareWorkingConversation(for prompt: SourceEntry, model: ModelID, retrying: Bool) async throws
        -> (Conversation, fedThrough: SourceEntryID?)
    {
        do {
            return try await workingConversation(for: prompt, model: model, retrying: retrying)
        } catch PiDurableError.sessionFailed {
            // Recovery happens before submitting the prompt, so it cannot replay any Writes.
            try await resetWorkingHarness()
            return try await workingConversation(for: prompt, model: model, retrying: false, alreadyReset: true)
        }
    }

    private func resetWorkingHarness() async throws {
        try await closeHarness()
        saveWorkingState(nil)
        // The Kit tracks task IDs in memory. Remove obsolete rows only after its scheduler has closed.
        try source.deleteKitConversations()
        harness = try await reopenHarness()
    }

    /// The kit conversation `prompt`'s Turn runs in, holding every Source entry before `prompt` but not `prompt`
    /// itself, and the last of those entries.
    ///
    /// Normally the existing conversation, fed what Source gained since. When retrying, or when the existing one is
    /// still busy with a call the watchdog abandoned, a fork without the last prompt, so it is never sent twice and a
    /// hung call cannot block the Chat. Rebuilt from Source when there is none, or Source was reordered.
    ///
    /// When the Turn is cold (Brain changed, idle past the cache-idle threshold, or almost no cached tokens last time),
    /// compacts older context before sending (§3.9), keeping the newest ~16K tokens word for word and dropping only
    /// what the Writer's cursor has passed.
    private func workingConversation(
        for prompt: SourceEntry, model: ModelID, retrying: Bool, alreadyReset: Bool = false
    ) async throws
        -> (Conversation, fedThrough: SourceEntryID?)
    {
        let agent = AgentChange(
            model: ModelRef(provider: ProviderID(model.provider), modelId: model.model), thinkingLevel: .medium)
        let reorderCount = source.reorderCount
        let state = loadWorkingState()
        var conversation: Conversation?
        var currentFedThrough = state?.fedThrough
        if let state, state.reorderCount == reorderCount,
            let existing = try await harness.conversation(ConversationID(state.conversation))
        {
            let view = try await existing.view()
            if !retrying, !view.isBusy {
                conversation = existing
            } else {
                let entries = view.entries
                switch entries.lastIndex(where: { $0.kind == .user || $0.kind == "zwei.user" }) {
                case nil where !view.isBusy: conversation = existing
                case nil: conversation = nil
                case let lastUser? where lastUser == entries.startIndex: conversation = nil
                case let lastUser?: conversation = try await existing.fork(at: entries[lastUser - 1].id)
                }
            }
            if let conversation {
                let unfed = try source.entries(after: currentFedThrough).filter { SourceEntry.ordered($0, before: prompt) }
                let drafts = Self.history(Array(unfed))
                if !drafts.isEmpty {
                    try await harness.commit { tx in
                        for draft in drafts { try await tx.append(draft, to: conversation.id) }
                    }
                    currentFedThrough = unfed.last?.id ?? currentFedThrough
                }
            }
        }
        var before = try source.page(before: prompt.id, limit: 1).last?.id
        if conversation == nil, source.url != nil, !alreadyReset {
            try await resetWorkingHarness()
        }
        if let currentBrain = model.brain {
            try await harness.updateSettings(Self.kitSettings(for: configuration.workingContext, brain: currentBrain))
        }
        if let conversation {
            try await conversation.configure(agent)
            if let currentBrain = model.brain,
                configuration.workingContext.evaluateCold(
                    previous: state?.lastRequest,
                    currentBrain: currentBrain,
                    now: configuration.clock()
                ) != nil
            {
                // Run the Writer just before compaction if wired (§2.4), then feed any new entries (such as a fresh
                // `.memoryUpdated` entry) that landed before `prompt`.
                if let prepare = configuration.prepareForCompaction {
                    await prepare()
                    let postPrepUnfed = try source.entries(after: currentFedThrough).filter {
                        SourceEntry.ordered($0, before: prompt)
                    }
                    let postPrepDrafts = Self.history(Array(postPrepUnfed))
                    if !postPrepDrafts.isEmpty {
                        try await harness.commit { tx in
                            for draft in postPrepDrafts { try await tx.append(draft, to: conversation.id) }
                        }
                        before = try source.page(before: prompt.id, limit: 1).last?.id
                    }
                }
                // A failed compaction never fails the Turn: it sends the longer context instead.
                try? await compactBeforeSending(conversation, brain: currentBrain)
            }
        } else {
            let drafts = Self.history(try source.entries(after: nil).filter { SourceEntry.ordered($0, before: prompt) })
            conversation = try await harness.createConversation(agent: agent) { tx, id in
                for draft in drafts { try await tx.append(draft, to: id) }
            }
        }
        guard let conversation else { preconditionFailure("A working conversation was found or created") }
        saveWorkingState(
            WorkingState(
                conversation: Int(conversation.id.rawValue),
                fedThrough: before,
                reorderCount: reorderCount,
                lastRequest: state?.lastRequest))
        return (conversation, before)
    }

    /// Compacts `conversation` synchronously before a cold Turn sends, adjusting `keepRecentTokens` so PiDurableKit
    /// never cuts through entries after the Writer's cursor.
    private func compactBeforeSending(_ conversation: Conversation, brain: Brain) async throws {
        let policy = configuration.workingContext
        let budget = policy.budget(for: brain)
        var effectiveKeep = budget.keepRecentTokens
        if let cursorID = await configuration.writerCursor?(),
            let cursorEntry = try? source.entry(cursorID),
            let contextView = try? await conversation.context()
        {
            effectiveKeep = CompactionSummarizer.effectiveKeepRecentTokens(
                view: contextView,
                baseKeepRecentTokens: budget.keepRecentTokens,
                source: source,
                cursorEntry: cursorEntry
            )
        }

        // The kit's cut follows `keepRecentTokens`, so widen it for this one compaction, then restore it.
        let adjusted = effectiveKeep != budget.keepRecentTokens
        if adjusted {
            try await harness.updateSettings(
                Self.kitSettings(for: policy, brain: brain, keepRecentOverride: effectiveKeep))
        }
        do {
            _ = try await harness.waitForTask(try await conversation.compact())
        } catch {
            if adjusted { try? await harness.updateSettings(Self.kitSettings(for: policy, brain: brain)) }
            throw error
        }
        if adjusted { try await harness.updateSettings(Self.kitSettings(for: policy, brain: brain)) }
    }

    /// After a Turn: the conversation also holds the Turn's message and reply. If anything else landed in Source
    /// after `before` meanwhile (another device's Turn), the conversation no longer matches Source's order, so it is
    /// dropped and rebuilt before the next Turn.
    func recordFed(
        _ conversation: Conversation,
        before: SourceEntryID?,
        turn message: SourceEntry,
        reply: SourceEntry,
        lastRequest: WorkingContextSnapshot? = nil
    ) {
        guard var state = loadWorkingState(), state.conversation == Int(conversation.id.rawValue),
            let since = try? source.entries(after: before)
        else { return }
        let toolCallIDs = Set(since.filter { $0.kind == .toolCall && $0.target == message.id }.map(\.id))
        let others = since.filter { entry in
            entry.id != message.id
                && entry.target != message.id
                && !(entry.kind == .item && entry.target.map { toolCallIDs.contains($0) } == true)
        }
        if others.isEmpty {
            state.fedThrough = reply.id
            if let lastRequest {
                state.lastRequest = lastRequest
            }
            saveWorkingState(state)
        } else {
            saveWorkingState(nil)
        }
    }

    /// The kit entries that replay Source entries for the model: your messages, tool call Items (as compact
    /// summaries with Item IDs so follow-up Turns can call `read_item`), and replies that answered (a stopped reply
    /// only if it has text). Entries of other kinds are left out until their tickets say how they read.
    static func history(_ entries: [SourceEntry]) -> [PiDurableKit.EntryDraft] {
        let entries = RunLeftovers.removed(from: entries.filter { !$0.isForgotten })
        var itemsByToolCall: [SourceEntryID: [SourceEntry]] = [:]
        var turnsWithToolCalls: Set<SourceEntryID> = []
        for entry in entries {
            if entry.kind == .toolCall, let target = entry.target {
                turnsWithToolCalls.insert(target)
            } else if entry.kind == .item, let target = entry.target {
                itemsByToolCall[target, default: []].append(entry)
            }
        }
        var drafts: [PiDurableKit.EntryDraft] = []
        for entry in entries {
            let provenance: JSONObject = [
                CompactionSummarizer.sourceIDKey: .string(entry.id.description),
                CompactionSummarizer.writtenAtKey: .number(entry.writtenAt.timeIntervalSince1970),
                CompactionSummarizer.kindKey: .string(entry.kind.rawValue),
            ]
            switch entry.kind {
            case .message:
                let user = UserMessage(content: [.text(entry.text)], timestamp: entry.writtenAt)
                drafts.append(
                    PiDurableKit.EntryDraft(kind: .user, data: .object(provenance), model: [.user(user)]))
            case .toolCall:
                let toolName = entry.toolCall?.toolName ?? entry.text
                let storedItems = (itemsByToolCall[entry.id] ?? []).compactMap { itemEntry -> ItemSummaryFormatter.StoredItem? in
                    guard let payload = itemEntry.item else { return nil }
                    let pages = max(1, (payload.fullTextBytes + ItemPaging.defaultPageSizeChars - 1) / ItemPaging.defaultPageSizeChars)
                    return ItemSummaryFormatter.StoredItem(entry: itemEntry, payload: payload, pageCount: pages)
                }
                guard !storedItems.isEmpty else { continue }
                let formatted = ItemSummaryFormatter.format(items: storedItems)
                let note = UserMessage(
                    content: [.text("[Tool \(toolName)]\n\(formatted)")], timestamp: entry.writtenAt)
                var data = provenance
                data["zweiToolName"] = .string(toolName)
                data["zweiToolText"] = .string(formatted)
                drafts.append(
                    PiDurableKit.EntryDraft(
                        kind: .user,
                        data: .object(data),
                        model: [.user(note)]))
            case .reply:
                guard entry.status == .complete || (entry.status == .stopped && !entry.text.isEmpty) else { continue }
                let alreadyReplayedViaItems = entry.target.map { turnsWithToolCalls.contains($0) } ?? false
                if !alreadyReplayedViaItems {
                    for result in entry.toolResults {
                        let note = UserMessage(
                            content: [.text("[Tool \(result.toolName)]\n\(result.text)")], timestamp: entry.writtenAt)
                        var data = provenance
                        data["zweiToolName"] = .string(result.toolName)
                        data["zweiToolText"] = .string(result.text)
                        drafts.append(
                            PiDurableKit.EntryDraft(
                                kind: .user,
                                data: .object(data),
                                model: [.user(note)]))
                    }
                }
                let assistant = AssistantMessage(
                    content: [.text(entry.text)], provider: ProviderID(entry.author?.provider ?? ""),
                    model: entry.author?.model ?? "", timestamp: entry.writtenAt)
                drafts.append(
                    PiDurableKit.EntryDraft(
                        kind: .assistant, data: .object(provenance), model: [.assistant(assistant)]))
            case .memoryUpdated:
                let note = UserMessage(content: [.text("[Memory updated]\n\(entry.text)")], timestamp: entry.writtenAt)
                drafts.append(
                    PiDurableKit.EntryDraft(kind: .user, data: .object(provenance), model: [.user(note)]))
            case .post, .workflowDraft:
                // A Post (or a Workflow draft) reads as a note, so a message straight after can refer to it and
                // acknowledge it (`acknowledge_post`).
                let label =
                    entry.kind == .post
                    ? "[Post \(entry.id) from \(entry.workflowName ?? "Zwei")]"
                    : "[Workflow draft, waiting for the user's Confirm]"
                let note = UserMessage(content: [.text("\(label)\n\(entry.text)")], timestamp: entry.writtenAt)
                drafts.append(
                    PiDurableKit.EntryDraft(kind: .user, data: .object(provenance), model: [.user(note)]))
            case .proposal, .proposalConfirm, .proposalCancel, .writeResult, .writeUndo:
                let note = UserMessage(content: [.text(Self.writeNote(entry))], timestamp: entry.writtenAt)
                drafts.append(
                    PiDurableKit.EntryDraft(kind: .user, data: .object(provenance), model: [.user(note)]))
            default:
                continue
            }
        }
        return drafts
    }

    /// How a Proposal and its lifecycle read for the model, so a reply can revise or refer to it.
    private static func writeNote(_ entry: SourceEntry) -> String {
        switch entry.kind {
        case .proposal:
            let writes = (entry.proposal?.writes ?? []).map { write in
                let arguments = write.arguments.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
                return "- \(write.summary) [\(write.toolName) \(arguments.joined(separator: ", "))]"
            }
            return "[Open Proposal, waiting for Confirm, Cancel or a revision]\n\(writes.joined(separator: "\n"))"
        case .proposalConfirm: return "[Proposal confirmed]"
        case .proposalCancel: return "[Proposal cancelled]"
        case .writeUndo: return "[Write undone]\n\(entry.text)"
        default: return "[Writes done]\n\(entry.text)"
        }
    }
}
