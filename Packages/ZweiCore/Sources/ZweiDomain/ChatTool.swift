import Foundation

/// Context for one tool invocation: the Turn it belongs to.
public struct ToolContext: Sendable, Hashable {
    /// The Turn's message. The same for every tool call in one Turn; the next Turn has another.
    public let turn: EntryID
    /// The Items tool results brought in earlier in the Turn, by their Item ID (their Source entry), so a Write can
    /// point back at the email, PR or event it came from.
    public let items: [EntryID: ItemPayload]

    public init(turn: EntryID, items: [EntryID: ItemPayload] = [:]) {
        self.turn = turn
        self.items = items
    }
}

/// The result of running a ``ChatTool``: text for the model, optional structured ``ItemDraft``s to store in Source,
/// an optional footer note appended after formatted Item summaries, and any structured email citations.
public struct ChatToolOutput: Hashable, Sendable {
    public var text: String
    public var items: [ItemDraft]
    public var footer: String?
    public var citations: [EmailCitation]
    /// For Write tools that ran directly: the structured execution outcome (with link and optional Undo).
    public var writeExecution: WriteExecutionResult?

    public init(
        text: String,
        items: [ItemDraft] = [],
        footer: String? = nil,
        citations: [EmailCitation] = [],
        writeExecution: WriteExecutionResult? = nil
    ) {
        self.text = text
        self.items = items
        self.footer = footer
        self.citations = citations
        self.writeExecution = writeExecution
    }
}

/// A tool the model may call, in Zwei's own terms. ZweiEngine turns it into a kit tool; nothing else sees the kit.
public struct ChatTool: Sendable {
    public var name: String
    public var description: String
    /// The tool's arguments, all strings, by name, with a description of each for the model.
    public var parameters: [String: String]
    public var optionalParameters: Set<String> = []
    public var replaySafe = true
    /// Runs the tool with its arguments and Turn context. Its result goes to the model as text; throwing gives the
    /// model an error result.
    public var execute: @Sendable (_ arguments: [String: String], _ context: ToolContext) async throws -> ChatToolOutput
    /// Non-nil for Write tools; tells the engine's `beforeTool` hook how to check permission by message and build
    /// a Proposal when permission is not clear.
    public var writeSpec: WriteToolSpec?

    public var isWrite: Bool { writeSpec != nil }

    public init(
        name: String, description: String, parameters: [String: String] = [:],
        writeSpec: WriteToolSpec? = nil,
        run: @escaping @Sendable (_ arguments: [String: String]) async throws -> String
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.writeSpec = writeSpec
        self.execute = { arguments, _ in ChatToolOutput(text: try await run(arguments)) }
    }

    public init(
        name: String, description: String, parameters: [String: String] = [:],
        writeSpec: WriteToolSpec? = nil,
        execute: @escaping @Sendable (_ arguments: [String: String]) async throws -> ChatToolOutput
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.writeSpec = writeSpec
        self.execute = { arguments, _ in try await execute(arguments) }
    }

    public init(
        name: String, description: String, parameters: [String: String] = [:],
        writeSpec: WriteToolSpec? = nil,
        execute: @escaping @Sendable (_ arguments: [String: String], _ context: ToolContext) async throws -> String
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.writeSpec = writeSpec
        self.execute = { arguments, context in ChatToolOutput(text: try await execute(arguments, context)) }
    }

    public init(
        name: String, description: String, parameters: [String: String] = [:],
        writeSpec: WriteToolSpec? = nil,
        executeOutput: @escaping @Sendable (_ arguments: [String: String], _ context: ToolContext) async throws -> ChatToolOutput
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.writeSpec = writeSpec
        self.execute = executeOutput
    }
}
