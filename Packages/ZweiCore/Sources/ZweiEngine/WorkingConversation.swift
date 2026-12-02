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
    }

    static let workingStateKey = "engine.workingState"

    private func loadWorkingState() -> WorkingState? {
        guard let data = try? source.localValue(for: Self.workingStateKey) else { return nil }
        return try? JSONDecoder().decode(WorkingState.self, from: data)
    }

    private func saveWorkingState(_ state: WorkingState?) {
        try? source.setLocalValue(state.flatMap { try? JSONEncoder().encode($0) }, for: Self.workingStateKey)
    }

    /// The kit conversation `prompt`'s Turn runs in, holding every Source entry before `prompt` but not `prompt`
    /// itself, and the last of those entries.
    ///
    /// Normally the existing conversation, fed what Source gained since. When retrying, or when the existing one is
    /// still busy with a call the watchdog abandoned, a fork without the last prompt, so it is never sent twice and a
    /// hung call cannot block the Chat. Rebuilt from Source when there is none, or Source was reordered.
    func workingConversation(for prompt: SourceEntry, model: ModelID, retrying: Bool) async throws
        -> (Conversation, fedThrough: SourceEntryID?)
    {
        let agent = AgentChange(
            model: ModelRef(provider: ProviderID(model.provider), modelId: model.model), thinkingLevel: .medium)
        let reorderCount = source.reorderCount
        let state = loadWorkingState()
        var conversation: Conversation?
        if let state, state.reorderCount == reorderCount,
            let existing = try await harness.conversation(ConversationID(state.conversation))
        {
            let view = try await existing.view()
            if !retrying, !view.isBusy {
                conversation = existing
            } else {
                let entries = view.entries
                switch entries.lastIndex(where: { $0.kind == .user }) {
                case nil where !view.isBusy: conversation = existing
                case nil: conversation = nil
                case let lastUser? where lastUser == entries.startIndex: conversation = nil
                case let lastUser?: conversation = try await existing.fork(at: entries[lastUser - 1].id)
                }
            }
            if let conversation {
                let unfed = try source.entries(after: state.fedThrough).filter { SourceEntry.ordered($0, before: prompt) }
                let drafts = Self.history(Array(unfed))
                if !drafts.isEmpty {
                    try await harness.commit { tx in
                        for draft in drafts { try await tx.append(draft, to: conversation.id) }
                    }
                }
            }
        }
        let before = try source.page(before: prompt.id, limit: 1).last?.id
        if let conversation {
            try await conversation.configure(agent)
        } else {
            let drafts = Self.history(try source.entries(after: nil).filter { SourceEntry.ordered($0, before: prompt) })
            conversation = try await harness.createConversation(agent: agent) { tx, id in
                for draft in drafts { try await tx.append(draft, to: id) }
            }
        }
        guard let conversation else { preconditionFailure("A working conversation was found or created") }
        saveWorkingState(
            WorkingState(conversation: Int(conversation.id.rawValue), fedThrough: before, reorderCount: reorderCount))
        return (conversation, before)
    }

    /// After a Turn: the conversation also holds the Turn's message and reply. If anything else landed in Source
    /// after `before` meanwhile (another device's Turn), the conversation no longer matches Source's order, so it is
    /// dropped and rebuilt before the next Turn.
    func recordFed(_ conversation: Conversation, before: SourceEntryID?, turn message: SourceEntry, reply: SourceEntry)
    {
        guard var state = loadWorkingState(), state.conversation == Int(conversation.id.rawValue),
            let since = try? source.entries(after: before)
        else { return }
        let others = since.filter { $0.id != message.id && $0.target != message.id }
        if others.isEmpty {
            state.fedThrough = reply.id
            saveWorkingState(state)
        } else {
            saveWorkingState(nil)
        }
    }

    /// The kit entries that replay Source entries for the model: your messages, and replies that answered (a stopped
    /// reply only if it has text). Entries of other kinds are left out until their tickets say how they read.
    static func history(_ entries: [SourceEntry]) -> [PiDurableKit.EntryDraft] {
        var drafts: [PiDurableKit.EntryDraft] = []
        for entry in entries {
            switch entry.kind {
            case .message:
                let user = UserMessage(content: [.text(entry.text)], timestamp: entry.writtenAt)
                drafts.append(PiDurableKit.EntryDraft(kind: .user, model: [.user(user)]))
            case .reply:
                guard entry.status == .complete || (entry.status == .stopped && !entry.text.isEmpty) else { continue }
                for result in entry.toolResults {
                    let note = UserMessage(
                        content: [.text("[Tool \(result.toolName)]\n\(result.text)")], timestamp: entry.writtenAt)
                    drafts.append(
                        PiDurableKit.EntryDraft(
                            kind: .user,
                            data: .object([
                                "zweiToolName": .string(result.toolName), "zweiToolText": .string(result.text),
                            ]),
                            model: [.user(note)]))
                }
                let assistant = AssistantMessage(
                    content: [.text(entry.text)], provider: ProviderID(entry.author?.provider ?? ""),
                    model: entry.author?.model ?? "", timestamp: entry.writtenAt)
                drafts.append(PiDurableKit.EntryDraft(kind: .assistant, model: [.assistant(assistant)]))
            default:
                continue
            }
        }
        return drafts
    }
}
