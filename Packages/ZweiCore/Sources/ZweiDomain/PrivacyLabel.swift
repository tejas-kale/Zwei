import Foundation

/// What a privacy classifier says about one message: a tier and how sure it is (0 to 1).
public struct Classification: Hashable, Codable, Sendable {
    public var tier: Tier
    public var confidence: Double

    public init(tier: Tier, confidence: Double) {
        self.tier = tier
        self.confidence = confidence
    }
}

/// Labels a message P1 or P2 before it is sent. The live one is Apple's on-device model with guided generation
/// (`ZweiApple.OnDeviceClassifier`); tests use fakes.
///
/// The engine bounds every call with a timeout and treats an error, a timeout or low confidence as P2.
public protocol PrivacyClassifier: Sendable {
    /// The model that classifies, for the audit log.
    var model: ModelID { get }
    func classify(_ text: String) async throws -> Classification
}

/// Why a classifier call gave no usable answer. Each one makes the draft P2.
public enum ClassifierFailure: Hashable, Codable, Sendable {
    case timedOut
    case error(String)
    /// The classifier answered below the engine's minimum confidence.
    case lowConfidence(Double)
    /// No classifier is configured.
    case unavailable
}

/// A rule that forces P2 whatever the classifier says.
public enum PrivacyRule: String, Hashable, Codable, Sendable, CaseIterable {
    case emailAddress
    case iban
    case phoneNumber
    case keyLikeString
}

/// Why a draft has its suggested label.
public enum LabelReason: Hashable, Codable, Sendable {
    /// The classifier answered with this confidence.
    case classifier(confidence: Double)
    /// These rules matched, so the draft is P2 whatever the classifier said.
    case rules([PrivacyRule])
    /// The classifier failed, so the draft is P2.
    case failedClosed(ClassifierFailure)
}

/// One change the user made to a draft's label.
public struct LabelFlip: Hashable, Codable, Sendable {
    public var from: Tier
    public var to: Tier
    public var at: Date

    public init(from: Tier, to: Tier, at: Date) {
        self.from = from
        self.to = to
        self.at = at
    }
}

/// The label the chip shows for the message being typed.
public struct DraftLabel: Hashable, Codable, Sendable {
    /// The text that was classified.
    public var text: String
    /// What the classifier and the rules suggest.
    public var suggested: Tier
    public var reason: LabelReason
    /// The label the message will be sent with: the suggestion, or the user's flip.
    public var label: Tier
    /// The user's flips on this draft, oldest first.
    public var flips: [LabelFlip]

    public init(text: String, suggested: Tier, reason: LabelReason, label: Tier, flips: [LabelFlip] = []) {
        self.text = text
        self.suggested = suggested
        self.reason = reason
        self.label = label
        self.flips = flips
    }

    /// Whether rules force P2, so the label cannot be lowered.
    public var isForcedByRules: Bool {
        if case .rules = reason { true } else { false }
    }
}

/// A sent message with its labels: the raw material for training a better classifier later. Kept on this device.
public struct TrainingExample: Hashable, Codable, Sendable, Identifiable {
    public var id: MessageID { messageID }
    public var messageID: MessageID
    public var chatID: ChatID
    public var text: String
    public var suggested: Tier
    public var reason: LabelReason
    /// The label the message was sent with.
    public var label: Tier
    public var flips: [LabelFlip]
    public var createdAt: Date

    public init(
        messageID: MessageID, chatID: ChatID, text: String, suggested: Tier, reason: LabelReason, label: Tier,
        flips: [LabelFlip], createdAt: Date
    ) {
        self.messageID = messageID
        self.chatID = chatID
        self.text = text
        self.suggested = suggested
        self.reason = reason
        self.label = label
        self.flips = flips
        self.createdAt = createdAt
    }
}

/// Where training examples live. Local only: they hold message text and are never synced.
public protocol TrainingExampleStore: Sendable {
    func add(_ example: TrainingExample) async throws
    func all() async throws -> [TrainingExample]
}

public actor InMemoryTrainingExampleStore: TrainingExampleStore {
    private var examples: [TrainingExample] = []
    public init() {}
    public func add(_ example: TrainingExample) { examples.append(example) }
    public func all() -> [TrainingExample] { examples }
}

/// One training example per line of a JSON Lines file, appended.
public actor JSONLinesTrainingExampleStore: TrainingExampleStore {
    private let url: URL
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    public init(url: URL) { self.url = url }

    public func add(_ example: TrainingExample) throws {
        var line = try encoder.encode(example)
        line.append(0x0A)
        if FileManager.default.fileExists(atPath: url.path) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } else {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try line.write(to: url, options: .atomic)
        }
    }

    public func all() throws -> [TrainingExample] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try Data(contentsOf: url).split(separator: 0x0A).map {
            try decoder.decode(TrainingExample.self, from: Data($0))
        }
    }
}

/// One classifier call, as the engine reports it for the audit log. No message text.
public struct ClassifierCall: Hashable, Codable, Sendable {
    public enum Outcome: Hashable, Codable, Sendable {
        case labelled(Classification)
        case failed(ClassifierFailure)
    }

    public var model: ModelID
    public var startedAt: Date
    public var duration: Duration
    public var outcome: Outcome

    public init(model: ModelID, startedAt: Date, duration: Duration, outcome: Outcome) {
        self.model = model
        self.startedAt = startedAt
        self.duration = duration
        self.outcome = outcome
    }
}
