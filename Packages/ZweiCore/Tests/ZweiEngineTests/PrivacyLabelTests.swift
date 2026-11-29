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

        await harness.engine.labelDraft("What shall I cook tonight?", in: chat.id)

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
        await harness.engine.labelDraft("Lunch plans", in: chat.id)

        #expect(ContinuousClock.now - started < .seconds(2))
        let draft = try await announcedDraft(harness, in: chat.id)
        #expect(draft.label == .p2)
        #expect(draft.reason == .failedClosed(failure))
    }

    @Test func aFailingClassifierFailsClosedToP2() async throws {
        let harness = try await harness(FakeClassifier(.failure))
        let chat = try await harness.engine.newChat()

        await harness.engine.labelDraft("Lunch plans", in: chat.id)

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

        await harness.engine.labelDraft("Lunch plans", in: chat.id)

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

        await harness.engine.labelDraft(text, in: chat.id)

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

        await harness.engine.labelDraft(text, in: chat.id)

        #expect(try await announcedDraft(harness, in: chat.id).reason == .classifier(confidence: 0.9))
    }

    // MARK: Flips and training examples

    @Test func raisingIsFreeAndTheSentMessageKeepsTheFlipAsATrainingExample() async throws {
        let harness = try await harness(FakeClassifier(.label(.p1, confidence: 0.9)))
        let engine = harness.engine
        let chat = try await engine.newChat()
        await engine.labelDraft("My landlord wants more rent", in: chat.id)

        try await engine.relabel(to: .p2, in: chat.id)
        #expect(try await announcedDraft(harness, in: chat.id, number: 2).label == .p2)
        let sent = try await engine.send("My landlord wants more rent", label: .p2, in: chat.id)

        #expect(sent.label == .p2)
        let examples = await examples.all()
        #expect(examples.count == 1)
        let example = try #require(examples.first)
        #expect(example.messageID == sent.id)
        #expect(example.chatID == chat.id)
        #expect(example.text == "My landlord wants more rent")
        #expect(example.suggested == .p1)
        #expect(example.reason == .classifier(confidence: 0.9))
        #expect(example.label == .p2)
        #expect(example.flips.map { [$0.from, $0.to] } == [[.p1, .p2]])
    }

    @Test func loweringAsksForConfirmation() async throws {
        let harness = try await harness(FakeClassifier(.label(.p2, confidence: 0.8)))
        let engine = harness.engine
        let chat = try await engine.newChat()
        await engine.labelDraft("Notes from my GP visit", in: chat.id)

        await #expect(throws: ChatEngineError.lowerLabelNeedsConfirmation(chat.id)) {
            try await engine.relabel(to: .p1, in: chat.id)
        }
        try await engine.relabel(to: .p1, confirmed: true, in: chat.id)
        #expect(try await announcedDraft(harness, in: chat.id, number: 2).label == .p1)
        try await engine.send("Notes from my GP visit", label: .p1, in: chat.id)

        let example = try #require(await examples.all().first)
        #expect(example.suggested == .p2)
        #expect(example.label == .p1)
        #expect(example.flips.map { [$0.from, $0.to] } == [[.p2, .p1]])
    }

    @Test func aRuleForcedLabelCannotBeLoweredEvenOnSend() async throws {
        let harness = try await harness(FakeClassifier())
        let engine = harness.engine
        let chat = try await engine.newChat()
        let text = "Ping me at sam@example.org"
        await engine.labelDraft(text, in: chat.id)

        await #expect(throws: ChatEngineError.labelForcedByRules(chat.id)) {
            try await engine.relabel(to: .p1, confirmed: true, in: chat.id)
        }
        let sent = try await engine.send(text, label: .p1, in: chat.id)

        #expect(sent.label == .p2)
        #expect(try await engine.messages(in: chat.id).first?.label == .p2)
        #expect(await examples.all().first?.reason == .rules([.emailAddress]))
    }

    @Test func aMessageSentWithoutADraftIsStillClassifiedAndKept() async throws {
        let classifier = FakeClassifier(.label(.p1, confidence: 0.85))
        let harness = try await harness(classifier)
        let chat = try await harness.engine.newChat()

        try await harness.engine.send("Quick question", label: .p1, in: chat.id)

        #expect(classifier.received == ["Quick question"])
        let example = try #require(await examples.all().first)
        #expect(example.suggested == .p1)
        #expect(example.label == .p1)
        #expect(example.flips.isEmpty)
    }

    @Test func aFlipHoldsWhileTypingUnlessTheSuggestionRises() async throws {
        let classifier = FakeClassifier(
            .label(.p2, confidence: 0.8), .label(.p2, confidence: 0.8))
        let harness = try await harness(classifier)
        let engine = harness.engine
        let chat = try await engine.newChat()
        await engine.labelDraft("About my", in: chat.id)
        try await engine.relabel(to: .p1, confirmed: true, in: chat.id)

        // Still P2 by the classifier, as when the user lowered it: the user's P1 holds.
        let held = try #require(await engine.labelDraft("About my trip", in: chat.id))
        #expect(held.label == .p1)

        // A rule now matches, which is stricter: back to P2.
        let raised = try #require(await engine.labelDraft("About my trip, call +44 20 7946 0958", in: chat.id))
        #expect(raised.label == .p2)
    }

    @Test func aStaleAnswerNeverReplacesAFresherOne() async throws {
        let classifier = FakeClassifier(.stall(.milliseconds(200)), .label(.p2, confidence: 0.9))
        let harness = try await harness(classifier, timeout: .seconds(1))
        let engine = harness.engine
        let chat = try await engine.newChat()

        async let slow = engine.labelDraft("Hel", in: chat.id)
        try await Task.sleep(for: .milliseconds(50))
        let fresh = await engine.labelDraft("Hello doctor", in: chat.id)

        #expect(await slow == nil)
        #expect(fresh?.text == "Hello doctor")
        try await Task.sleep(for: .milliseconds(100))
        let drafts = harness.events.compactMap { event -> String? in
            if case .draftLabelChanged(chat.id, let draft) = event { draft.text } else { nil }
        }
        #expect(drafts == ["Hello doctor"])
    }

    // MARK: The audit log's feed

    @Test func everyClassifierCallIsReportedWithoutText() async throws {
        let classifier = FakeClassifier(.label(.p1, confidence: 0.9), .stall(.seconds(5)))
        let harness = try await harness(classifier)
        let chat = try await harness.engine.newChat()

        await harness.engine.labelDraft("Weekend plans", in: chat.id)
        await harness.engine.labelDraft("Weekend plans?", in: chat.id)
        // Rules decide this one; the classifier is not called.
        await harness.engine.labelDraft("Weekend plans, mail jo@example.com", in: chat.id)

        let reported = calls.recorded
        #expect(reported.map(\.model) == [classifier.model, classifier.model])
        #expect(reported.map(\.outcome) == [
            .labelled(Classification(tier: .p1, confidence: 0.9)), .failed(.timedOut),
        ])
        #expect(reported.allSatisfy { $0.duration < .seconds(1) })
    }
}
