import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiEngine

/// A classifier that plays a script: one answer per call, in order.
final class FakeClassifier: PrivacyClassifier {
    enum Answer: Sendable {
        case label(Tier, confidence: Double)
        case failure
        case stall(Duration)
    }

    struct Failure: Error {}

    let model = ModelID(provider: "fake", model: "classifier")
    private let script = Mutex<[Answer]>([])
    private let seen = Mutex<[String]>([])

    init(_ answers: Answer...) { script.withLock { $0 = answers } }

    func then(_ answers: Answer...) { script.withLock { $0.append(contentsOf: answers) } }

    var received: [String] { seen.withLock { $0 } }

    func classify(_ text: String) async throws -> Classification {
        seen.withLock { $0.append(text) }
        let answer = script.withLock { $0.isEmpty ? Answer.failure : $0.removeFirst() }
        switch answer {
        case .label(let tier, let confidence): return Classification(tier: tier, confidence: confidence)
        case .failure: throw Failure()
        case .stall(let duration):
            try await Task.sleep(for: duration)
            return Classification(tier: .p1, confidence: 1)
        }
    }
}

/// Records what the engine reports about each classifier call (the audit log's feed).
final class CallRecorder: Sendable {
    private let calls = Mutex<[ClassifierCall]>([])
    var recorded: [ClassifierCall] { calls.withLock { $0 } }
    func record(_ call: ClassifierCall) { calls.withLock { $0.append(call) } }
}

@Suite struct PrivacyLabelTests {
    let examples = InMemoryTrainingExampleStore()
    let calls = CallRecorder()

    func harness(_ classifier: FakeClassifier?, timeout: Duration = .milliseconds(300)) async throws -> EngineHarness {
        let apple = ScriptedProvider(id: "apple", models: ["on-device"])
        apple.script(.text("Noted."), .text("Noted again."))
        let calls = calls
        return try await EngineHarness.make(
            providers: [apple], model: .appleOnDevice,
            labelling: Labelling(
                classifier: classifier, examples: examples, timeout: timeout, minimumConfidence: 0.7,
                report: { calls.record($0) }))
    }

    /// Waits for the n-th (1-based) draft label the engine announced for `chat`.
    func announcedDraft(_ harness: EngineHarness, in chat: ChatID, number n: Int = 1) async throws -> DraftLabel {
        try await eventually(.seconds(5)) {
            let drafts = harness.events.compactMap { event -> DraftLabel? in
                if case .draftLabelChanged(chat, let draft) = event { draft } else { nil }
            }
            return drafts.count >= n ? drafts[n - 1] : nil
        }
    }

    @Test func aConfidentClassifierLabelsTheDraft() async throws {
        let harness = try await harness(FakeClassifier(.label(.p1, confidence: 0.95)))
        let chat = try await harness.engine.newChat()

        try await harness.engine.labelDraft("What shall I cook tonight?", in: chat.id)

        let draft = try await announcedDraft(harness, in: chat.id)
        #expect(draft.text == "What shall I cook tonight?")
        #expect(draft.label == .p1)
        #expect(draft.reason == .classifier(confidence: 0.95))
    }

    @Test(arguments: [
        (FakeClassifier.Answer.label(.p1, confidence: 0.4), ClassifierFailure.lowConfidence(0.4)),
        (.stall(.seconds(5)), .timedOut),
    ])
    func anUnsureOrSlowClassifierFailsClosedToP2(answer: FakeClassifier.Answer, failure: ClassifierFailure)
        async throws
    {
        let harness = try await harness(FakeClassifier(answer))
        let chat = try await harness.engine.newChat()

        let started = ContinuousClock.now
        try await harness.engine.labelDraft("Lunch plans", in: chat.id)

        #expect(ContinuousClock.now - started < .seconds(2))
        let draft = try await announcedDraft(harness, in: chat.id)
        #expect(draft.label == .p2)
        #expect(draft.reason == .failedClosed(failure))
    }

    @Test func aFailingClassifierFailsClosedToP2() async throws {
        let harness = try await harness(FakeClassifier(.failure))
        let chat = try await harness.engine.newChat()

        try await harness.engine.labelDraft("Lunch plans", in: chat.id)

        let draft = try await announcedDraft(harness, in: chat.id)
        #expect(draft.label == .p2)
        guard case .failedClosed(.error) = draft.reason else {
            Issue.record("Expected an error failure, got \(draft.reason)")
            return
        }
    }

    @Test func withNoClassifierDraftsAreP2() async throws {
        let harness = try await harness(nil)
        let chat = try await harness.engine.newChat()

        try await harness.engine.labelDraft("Lunch plans", in: chat.id)

        #expect(try await announcedDraft(harness, in: chat.id) == DraftLabel(
            text: "Lunch plans", suggested: .p2, reason: .failedClosed(.unavailable), label: .p2))
    }
    @Test(arguments: [
        ("Write to me at priya.k@example.co.uk", PrivacyRule.emailAddress),
        ("Pay it to DE89 3704 0044 0532 0130 00 please", .iban),
        ("Send it to GB82WEST12345698765432", .iban),
        ("Call me on +49 151 2345 6789", .phoneNumber),
        ("my number is (020) 7946 0958", .phoneNumber),
        ("use sk-or-v1-3f9a8b7c6d5e4f3a2b1c0d9e8f7a6b5c", .keyLikeString),
        ("token ghp_A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8", .keyLikeString),
        ("AKIAIOSFODNN7EXAMPLE is the key id", .keyLikeString),
    ])
    func rulesForceP2WhateverTheClassifierSays(text: String, rule: PrivacyRule) async throws {
        let classifier = FakeClassifier(.label(.p1, confidence: 0.99))
        let harness = try await harness(classifier)
        let chat = try await harness.engine.newChat()

        try await harness.engine.labelDraft(text, in: chat.id)

        let draft = try await announcedDraft(harness, in: chat.id)
        #expect(draft.label == .p2)
        #expect(draft.reason == .rules([rule]))
    }

    @Test(arguments: [
        "Meet at 7:30 on 12.05.2026 by gate 14",
        "The answer is 42, and the year 1999 was fun",
        "Book a table for 4 at Café Müller",
        "Refactor the PrivacyClassifierTests suite",
    ])
    func ordinaryTextIsLeftToTheClassifier(text: String) async throws {
        let harness = try await harness(FakeClassifier(.label(.p1, confidence: 0.9)))
        let chat = try await harness.engine.newChat()

        try await harness.engine.labelDraft(text, in: chat.id)

        #expect(try await announcedDraft(harness, in: chat.id).reason == .classifier(confidence: 0.9))
    }
}
