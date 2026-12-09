import AVFoundation
import Foundation
import os
import Speech

/// On-device dictation with the Speech framework's `SpeechAnalyzer` and `DictationTranscriber`, in the device's
/// language. Audio never leaves the device.
actor SpeechAnalyzerTranscriber: Transcriber {
    private struct Session {
        let engine: AVAudioEngine
        let analyzer: SpeechAnalyzer
        let sink: TapSink
        let results: Task<Void, Never>
    }

    /// Feeds microphone buffers to the analyzer from the audio thread.
    private final class TapSink: @unchecked Sendable {
        let converter: AnalyzerInputConverter
        let input: AsyncStream<AnalyzerInput>.Continuation
        init(converter: AnalyzerInputConverter, input: AsyncStream<AnalyzerInput>.Continuation) {
            self.converter = converter
            self.input = input
        }

        func receive(_ buffer: AVAudioPCMBuffer) {
            do {
                for item in try converter.convert(buffer, at: nil) { input.yield(item) }
            } catch {
                SpeechAnalyzerTranscriber.logger.error("Audio conversion failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        /// Sends audio the converter still holds, then ends the input. Call after the tap is removed.
        func finish() {
            do {
                for item in try converter.flush() { input.yield(item) }
            } catch {
                SpeechAnalyzerTranscriber.logger.error("Audio flush failed: \(error.localizedDescription, privacy: .public)")
            }
            input.finish()
        }
    }

    static let logger = Logger(subsystem: "com.tejaskale.zwei", category: "Dictation")
    private var session: Session?

    /// The device's first preferred language, which may differ from the app's own (English-only) localisation.
    private static var deviceLocale: Locale {
        Locale(identifier: Locale.preferredLanguages.first ?? Locale.current.identifier)
    }

    func start(downloadProgress: @escaping @Sendable (Double) -> Void) async throws
        -> AsyncThrowingStream<TranscriptUpdate, any Error>
    {
        // A session left from an earlier start (its stop still queued) is ended first.
        await stop()
        guard await AVAudioApplication.requestRecordPermission() else { throw TranscriberError.microphoneDenied }

        let wanted = Self.deviceLocale
        let supported = await DictationTranscriber.supportedLocales
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: wanted),
              supported.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) })
        else {
            let language = wanted.localizedString(forIdentifier: wanted.identifier) ?? wanted.identifier
            throw TranscriberError.unsupportedLanguage(language)
        }

        let transcriber = DictationTranscriber(
            locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
            reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: [])
        try await Self.installModel(for: transcriber, progress: downloadProgress)
        try Task.checkCancellation()

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        try await analyzer.prepareToAnalyze(in: analyzerFormat)
        let converter = try await AnalyzerInputConverter.converter(compatibleWith: [transcriber])
        // Cancelled while preparing (a second tap during the download): never open the microphone.
        try Task.checkCancellation()

        let (updates, output) = AsyncThrowingStream<TranscriptUpdate, any Error>.makeStream()
        let results = Task { [weak self] in
            var reconciler = TranscriptReconciler()
            do {
                for try await result in transcriber.results {
                    let range = result.range
                    for update in reconciler.receive(
                        String(result.text.characters), start: range.start.seconds, end: range.end.seconds,
                        isFinal: result.isFinal)
                    {
                        output.yield(update)
                    }
                }
                output.finish()
            } catch {
                output.finish(throwing: error)
                // A failed recogniser must not leave the microphone open.
                await self?.stop()
            }
        }

        let (inputs, input) = AsyncStream<AnalyzerInput>.makeStream()
        let sink = TapSink(converter: converter, input: input)
        let engine = AVAudioEngine()
        do {
            #if os(iOS)
                let audioSession = AVAudioSession.sharedInstance()
                try audioSession.setCategory(.record, mode: .measurement)
                try audioSession.setActive(true)
            #endif
            let microphone = engine.inputNode
            let hardware = microphone.inputFormat(forBus: 0)
            // Installing a tap with no usable input raises an Objective-C exception that Swift cannot catch.
            guard hardware.sampleRate > 0, hardware.channelCount > 0 else {
                throw TranscriberError.unavailable("No microphone is available.")
            }
            microphone.installTap(onBus: 0, bufferSize: 4096, format: microphone.outputFormat(forBus: 0)) { buffer, _ in
                sink.receive(buffer)
            }
            engine.prepare()
            try engine.start()
            try await analyzer.start(inputSequence: inputs)
        } catch {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            input.finish()
            results.cancel()
            output.finish()
            await analyzer.cancelAndFinishNow()
            Self.deactivateAudioSession()
            throw error
        }
        session = Session(engine: engine, analyzer: analyzer, sink: sink, results: results)
        return updates
    }

    func stop() async {
        guard let session else { return }
        self.session = nil
        session.engine.inputNode.removeTap(onBus: 0)
        session.engine.stop()
        session.sink.finish()
        do {
            try await session.analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            Self.logger.error("Dictation did not finish cleanly: \(error.localizedDescription, privacy: .public)")
            await session.analyzer.cancelAndFinishNow()
        }
        Self.deactivateAudioSession()
    }

    /// Downloads the language's model through `AssetInventory` when it is not installed yet.
    private static func installModel(
        for transcriber: DictationTranscriber, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) else { return }
        progress(0)
        let reporter = Task {
            while !Task.isCancelled {
                progress(request.progress.fractionCompleted)
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { reporter.cancel() }
        try await request.downloadAndInstall()
        progress(1)
    }

    private static func deactivateAudioSession() {
        #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}
