import Foundation
import ZweiDomain

/// How the engine labels messages before they are sent.
public struct Labelling: Sendable {
    /// The classifier. With none, every draft is P2 (fail closed) and only the rules and the user decide.
    public var classifier: (any PrivacyClassifier)?
    /// Where sent messages' labels and flips are kept as training examples. With none, nothing is kept.
    public var examples: (any TrainingExampleStore)?
    /// How long one classifier call may take before the draft fails closed to P2.
    public var timeout: Duration
    /// Classifier answers below this confidence (0 to 1) fail closed to P2.
    public var minimumConfidence: Double
    /// Called once per classifier call, with no message text: the audit log's feed.
    public var report: @Sendable (ClassifierCall) async -> Void

    public init(
        classifier: (any PrivacyClassifier)? = nil, examples: (any TrainingExampleStore)? = nil,
        timeout: Duration = .seconds(1), minimumConfidence: Double = 0.7,
        report: @escaping @Sendable (ClassifierCall) async -> Void = { _ in }
    ) {
        self.classifier = classifier
        self.examples = examples
        self.timeout = timeout
        self.minimumConfidence = minimumConfidence
        self.report = report
    }

    /// No classifier and no training examples: drafts are P2 unless the user lowers them.
    public static let none = Labelling()
}

/// The drafts being typed in each chat, their labels and the user's flips.
actor Labeller {
    let labelling: Labelling
    private var drafts: [ChatID: DraftLabel] = [:]
    private var latestRequest: [ChatID: Int] = [:]

    init(_ labelling: Labelling) { self.labelling = labelling }

    /// Labels the draft. Returns `nil` when a newer call for the same chat started meanwhile, so a slow, stale
    /// answer never replaces a fresh one.
    func label(_ text: String, in chat: ChatID) async -> DraftLabel? {
        let request = latestRequest[chat, default: 0] + 1
        latestRequest[chat] = request
        let (suggested, reason) = await suggest(text)
        guard latestRequest[chat] == request else { return nil }
        var draft = DraftLabel(text: text, suggested: suggested, reason: reason, label: suggested)
        if let previous = drafts[chat], !previous.flips.isEmpty {
            // The user's flip holds while they keep typing, unless the new suggestion is stricter than before.
            draft.flips = previous.flips
            draft.label = suggested > previous.suggested ? max(previous.label, suggested) : previous.label
        }
        if draft.isForcedByRules { draft.label = .p2 }
        drafts[chat] = draft
        return draft
    }

    /// Changes the draft's label. Raising is free; lowering needs `confirmed`, and rules forbid it.
    func relabel(to tier: Tier, confirmed: Bool, in chat: ChatID) throws -> DraftLabel {
        guard var draft = drafts[chat] else { throw ChatEngineError.noDraftLabel(chat) }
        guard tier != draft.label else { return draft }
        if tier < draft.label {
            guard !draft.isForcedByRules else { throw ChatEngineError.labelForcedByRules(chat) }
            guard confirmed else { throw ChatEngineError.lowerLabelNeedsConfirmation(chat) }
        }
        draft.flips.append(LabelFlip(from: draft.label, to: tier, at: Date()))
        draft.label = tier
        drafts[chat] = draft
        return draft
    }

    /// The label a message is sent with: the one asked for, raised to P2 when rules match. Keeps the training
    /// example and clears the chat's draft.
    func labelForSending(_ text: String, asked label: Tier, message: MessageID, in chat: ChatID, at date: Date) async
        -> Tier
    {
        let draft: DraftLabel
        if let current = drafts[chat], current.text == text {
            draft = current
        } else {
            let (suggested, reason) = await suggest(text)
            draft = DraftLabel(text: text, suggested: suggested, reason: reason, label: label)
        }
        drafts[chat] = nil
        latestRequest[chat, default: 0] += 1
        let sent = draft.isForcedByRules ? .p2 : label
        try? await labelling.examples?.add(
            TrainingExample(
                messageID: message, chatID: chat, text: text, suggested: draft.suggested, reason: draft.reason,
                label: sent, flips: draft.flips, createdAt: date))
        return sent
    }

    private func suggest(_ text: String) async -> (Tier, LabelReason) {
        let rules = PrivacyRules.matches(in: text)
        if !rules.isEmpty { return (.p2, .rules(rules)) }
        guard let classifier = labelling.classifier else { return (.p2, .failedClosed(.unavailable)) }
        let startedAt = Date()
        let clock = ContinuousClock()
        let started = clock.now
        let rawOutcome = await Self.classify(text, with: classifier, timeout: labelling.timeout)
        let outcome: ClassifierCall.Outcome
        let result: (Tier, LabelReason)
        switch rawOutcome {
        case .labelled(let classification) where classification.confidence < labelling.minimumConfidence:
            outcome = .failed(.lowConfidence(classification.confidence))
            result = (.p2, .failedClosed(.lowConfidence(classification.confidence)))
        case .labelled(let classification):
            outcome = .labelled(classification)
            result = (classification.tier, .classifier(confidence: classification.confidence))
        case .failed(let failure):
            outcome = .failed(failure)
            result = (.p2, .failedClosed(failure))
        }
        await labelling.report(
            ClassifierCall(
                model: classifier.model, startedAt: startedAt, duration: clock.now - started, outcome: outcome))
        return result
    }

    private static func classify(_ text: String, with classifier: any PrivacyClassifier, timeout: Duration) async
        -> ClassifierCall.Outcome
    {
        await withTaskGroup(of: ClassifierCall.Outcome.self) { group in
            group.addTask {
                do { return .labelled(try await classifier.classify(text)) } catch {
                    return .failed(.error(String(describing: error)))
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return .failed(.timedOut)
            }
            let first = await group.next() ?? .failed(.timedOut)
            group.cancelAll()
            return first
        }
    }
}

extension ChatEngine {
    /// Labels the message being typed in `chat` and emits ``ChatEvent/draftLabelChanged(_:_:)``. Call it as the
    /// text changes (debounced); a stale answer is dropped.
    @discardableResult
    public func labelDraft(_ text: String, in chat: ChatID) async -> DraftLabel? {
        guard let draft = await labeller.label(text, in: chat) else { return nil }
        emit(.draftLabelChanged(chat, draft))
        return draft
    }

    /// Flips the draft's label. Raising (P1 to P2) is one tap; lowering needs `confirmed: true` (the view's
    /// "are you sure?") and is refused when rules force P2.
    ///
    /// - Throws: ``ChatEngineError/lowerLabelNeedsConfirmation(_:)``, ``ChatEngineError/labelForcedByRules(_:)``
    ///   or ``ChatEngineError/noDraftLabel(_:)``.
    @discardableResult
    public func relabel(to tier: Tier, confirmed: Bool = false, in chat: ChatID) async throws -> DraftLabel {
        let draft = try await labeller.relabel(to: tier, confirmed: confirmed, in: chat)
        emit(.draftLabelChanged(chat, draft))
        return draft
    }
}
