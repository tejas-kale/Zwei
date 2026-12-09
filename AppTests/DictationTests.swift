import Foundation
import Synchronization
import Testing
import ZweiConnectors
import ZweiDomain
import ZweiEngine
import ZweiSource

/// A transcriber the test speaks through: it reports download progress, then streams whatever the test yields.
final class FakeTranscriber: Transcriber {
    let updates: AsyncThrowingStream<TranscriptUpdate, any Error>
    private let continuation: AsyncThrowingStream<TranscriptUpdate, any Error>.Continuation
    private let startError: TranscriberError?
    private let downloadProgress: [Double]
    /// When set, the model download waits here until the test calls `finishDownload()`.
    private let downloadGate: AsyncStream<Void>?
    private let downloadGateContinuation: AsyncStream<Void>.Continuation?
    private let stops = Mutex(0)
    private let opens = Mutex(0)

    init(startError: TranscriberError? = nil, downloadProgress: [Double] = [], holdsDownload: Bool = false) {
        (updates, continuation) = AsyncThrowingStream.makeStream()
        self.startError = startError
        self.downloadProgress = downloadProgress
        if holdsDownload {
            let (gate, open) = AsyncStream<Void>.makeStream()
            (downloadGate, downloadGateContinuation) = (gate, open)
        } else {
            (downloadGate, downloadGateContinuation) = (nil, nil)
        }
    }

    var stopCount: Int { stops.withLock { $0 } }
    /// How many times listening began (the microphone would have opened).
    var openCount: Int { opens.withLock { $0 } }

    func say(_ text: String, final isFinal: Bool) { continuation.yield(TranscriptUpdate(text: text, isFinal: isFinal)) }
    func finishDownload() { downloadGateContinuation?.finish() }

    func start(downloadProgress report: @escaping @Sendable (Double) -> Void) async throws
        -> AsyncThrowingStream<TranscriptUpdate, any Error>
    {
        for fraction in downloadProgress { report(fraction) }
        if let downloadGate { for await _ in downloadGate {} }
        try Task.checkCancellation()
        if let startError { throw startError }
        opens.withLock { $0 += 1 }
        return updates
    }

    func stop() async {
        stops.withLock { $0 += 1 }
        continuation.finish()
    }
}

/// Dictation into the Chat composer through the `Transcriber` boundary, with no microphone.
@MainActor @Suite struct DictationTests {
    func started(_ transcriber: FakeTranscriber, source: SourceStore) async -> AppModel {
        let model = AppModel(geminiKeyStore: InMemoryGeminiKeyStore(), alertDelivery: .silent, transcriber: transcriber)
        await model.start(source: { source }, configuration: { source, _ in
            TurnRunner.Configuration(source: source, providers: .scripted([]))
        })
        return model
    }

    /// Ends a test's dictation session so no task outlives it.
    func stopped(_ composer: Composer) async {
        composer.stopDictation()
        await eventually { composer.dictation == .idle }
    }

    /// Lets the dictation task run until `condition` holds.
    func eventually(_ condition: () -> Bool) async {
        for _ in 0..<1000 where !condition() { await Task.yield() }
    }

    @Test func volatileTextIsReplacedByFinalTextInTheComposer() async throws {
        let transcriber = FakeTranscriber()
        let composer = await started(transcriber, source: try SourceStore.open(at: nil, device: DeviceID("mac"))).composer
        composer.draft = "Note:"

        composer.toggleDictation()
        await eventually { composer.dictation == .listening }
        #expect(composer.dictation == .listening)

        transcriber.say("remind me to call", final: false)
        await eventually { composer.volatileText == "remind me to call" }
        #expect(composer.volatileText == "remind me to call")
        #expect(composer.draft == "Note:")

        transcriber.say("Remind me to call Anna tomorrow.", final: true)
        await eventually { composer.volatileText.isEmpty }
        #expect(composer.volatileText.isEmpty)
        #expect(composer.draft == "Note: Remind me to call Anna tomorrow.")
        await stopped(composer)
    }

    @Test func stoppingKeepsTheTextWithoutSendingIt() async throws {
        let transcriber = FakeTranscriber()
        let source = try SourceStore.open(at: nil, device: DeviceID("mac"))
        let model = await started(transcriber, source: source)
        let composer = model.composer

        composer.toggleDictation()
        await eventually { composer.dictation == .listening }
        transcriber.say("Ich komme um acht.", final: true)
        transcriber.say("Bis", final: false)
        await eventually { composer.volatileText == "Bis" }

        composer.toggleDictation()
        await eventually { transcriber.stopCount == 1 && composer.dictation == .idle && composer.volatileText.isEmpty }

        #expect(transcriber.stopCount == 1)
        #expect(composer.dictation == .idle)
        // A volatile tail still showing when the stream ends is kept as typed text.
        #expect(composer.draft == "Ich komme um acht. Bis")
        #expect(try source.newest(10).isEmpty)
        #expect(!model.isReplying)
    }

    @Test func refusedPermissionPutsTheButtonInItsExplanatoryState() async throws {
        let transcriber = FakeTranscriber(startError: .microphoneDenied)
        let composer = await started(transcriber, source: try SourceStore.open(at: nil, device: DeviceID("mac"))).composer

        composer.toggleDictation()
        await eventually { composer.dictation == .denied }

        #expect(composer.dictation == .denied)
        #expect(composer.dictation.explanation?.contains("Microphone") == true)
        #expect(composer.draft.isEmpty)
    }

    @Test func aMissingModelDownloadsWithProgressThenListens() async throws {
        let transcriber = FakeTranscriber(downloadProgress: [0, 0.4], holdsDownload: true)
        let composer = await started(transcriber, source: try SourceStore.open(at: nil, device: DeviceID("mac"))).composer

        composer.toggleDictation()
        await eventually { composer.dictation == .downloading(0.4) }
        #expect(composer.dictation == .downloading(0.4))

        transcriber.finishDownload()
        await eventually { composer.dictation == .listening }
        #expect(composer.dictation == .listening)
        await stopped(composer)
    }

    @Test func dictationRecordsNoActivityCall() async throws {
        let transcriber = FakeTranscriber()
        let model = await started(transcriber, source: try SourceStore.open(at: nil, device: DeviceID("mac")))
        let composer = model.composer

        composer.toggleDictation()
        await eventually { composer.dictation == .listening }
        transcriber.say("Hello there.", final: true)
        await eventually { !composer.draft.isEmpty }
        composer.toggleDictation()
        await eventually { composer.dictation == .idle }

        #expect(composer.draft == "Hello there.")
        #expect(model.activityCalls().isEmpty)
    }

    @Test func sendingTakesTheShownWordsAndIgnoresLateResults() async throws {
        let transcriber = FakeTranscriber()
        let composer = await started(transcriber, source: try SourceStore.open(at: nil, device: DeviceID("mac"))).composer

        composer.toggleDictation()
        await eventually { composer.dictation == .listening }
        transcriber.say("Hello.", final: true)
        transcriber.say("wor", final: false)
        await eventually { composer.volatileText == "wor" }

        let sent = composer.takeDraft()
        // The recogniser settles the provisional words only after Send was tapped.
        transcriber.say("world.", final: true)
        await eventually { transcriber.stopCount == 1 }
        for _ in 0..<50 { await Task.yield() }

        #expect(sent == "Hello. wor")
        #expect(composer.draft.isEmpty)
        #expect(composer.volatileText.isEmpty)
        #expect(composer.dictation == .idle)
    }

    @Test func cancellingDuringTheDownloadNeverOpensTheMicrophone() async throws {
        let transcriber = FakeTranscriber(downloadProgress: [0.2], holdsDownload: true)
        let composer = await started(transcriber, source: try SourceStore.open(at: nil, device: DeviceID("mac"))).composer

        composer.toggleDictation()
        await eventually { composer.dictation == .downloading(0.2) }
        composer.toggleDictation()
        #expect(composer.dictation == .idle)

        transcriber.finishDownload()
        for _ in 0..<100 { await Task.yield() }

        #expect(transcriber.openCount == 0)
        #expect(composer.dictation == .idle)
    }

    @Test func aResultReplacesOnlyTheProvisionalWordsItOverlaps() {
        var reconciler = TranscriptReconciler()
        _ = reconciler.receive("I'll be", start: 0, end: 1, isFinal: false)
        #expect(reconciler.receive("there at", start: 1, end: 2, isFinal: false).last?.text == "I'll be there at")

        let updates = reconciler.receive("I'll be", start: 0, end: 1, isFinal: true)

        #expect(updates == [
            TranscriptUpdate(text: "I'll be", isFinal: true),
            TranscriptUpdate(text: "there at", isFinal: false),
        ])
        #expect(reconciler.receive("there at eight", start: 1, end: 2.5, isFinal: false).last?.text == "there at eight")
    }
}
