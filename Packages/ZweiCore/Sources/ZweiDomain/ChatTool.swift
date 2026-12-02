import Foundation

/// Context for one tool invocation: the Turn it belongs to.
public struct ToolContext: Sendable, Hashable {
    /// The Turn's message. The same for every tool call in one Turn; the next Turn has another.
    public let turn: EntryID

    public init(turn: EntryID) {
        self.turn = turn
    }
}

/// The result of running a ``ChatTool``: text for the model, optional structured ``ItemDraft``s to store in Source,
/// an optional footer note appended after formatted Item summaries, and any structured email citations.
public struct ChatToolOutput: Hashable, Sendable {
    public var text: String
    public var items: [ItemDraft]
    public var footer: String?
    public var citations: [EmailCitation]

    public init(
        text: String,
        items: [ItemDraft] = [],
        footer: String? = nil,
        citations: [EmailCitation] = []
    ) {
        self.text = text
        self.items = items
        self.footer = footer
        self.citations = citations
    }
}

/// A tool the model may call, in Zwei's own terms. ZweiEngine turns it into a kit tool; nothing else sees the kit.
public struct ChatTool: Sendable {
    public var name: String
    public var description: String
    /// The tool's arguments, all strings, by name, with a description of each for the model. All required.
    public var parameters: [String: String]
    /// Runs the tool with its arguments and Turn context. Its result goes to the model as text; throwing gives the
    /// model an error result.
    public var execute: @Sendable (_ arguments: [String: String], _ context: ToolContext) async throws -> ChatToolOutput

    public init(
        name: String, description: String, parameters: [String: String] = [:],
        run: @escaping @Sendable (_ arguments: [String: String]) async throws -> String
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.execute = { arguments, _ in ChatToolOutput(text: try await run(arguments)) }
    }

    public init(
        name: String, description: String, parameters: [String: String] = [:],
        execute: @escaping @Sendable (_ arguments: [String: String]) async throws -> ChatToolOutput
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.execute = { arguments, _ in try await execute(arguments) }
    }

    public init(
        name: String, description: String, parameters: [String: String] = [:],
        execute: @escaping @Sendable (_ arguments: [String: String], _ context: ToolContext) async throws -> String
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.execute = { arguments, context in ChatToolOutput(text: try await execute(arguments, context)) }
    }

    public init(
        name: String, description: String, parameters: [String: String] = [:],
        executeOutput: @escaping @Sendable (_ arguments: [String: String], _ context: ToolContext) async throws -> ChatToolOutput
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.execute = executeOutput
    }
}
