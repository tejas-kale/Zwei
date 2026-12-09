import Foundation
import Observation

/// Text heard so far. A volatile update is provisional and replaced by the next update; a final one is settled.
struct TranscriptUpdate: Sendable, Equatable {
    let text: String
    let isFinal: Bool
}

enum TranscriberError: Error, Equatable {
    case microphoneDenied
    /// The device's language has no on-device dictation model.
    case unsupportedLanguage(String)
    case unavailable(String)
}

/// Injectable speech-to-text boundary, so the composer runs without a microphone in tests. Transcription stays on
/// this device and makes no Call, so dictation adds nothing to Activity.
protocol Transcriber: Sendable {
    /// Asks for the microphone, installs the language's model if it is missing (reporting its download from 0 to 1),
    /// then starts listening. The stream ends after `stop()`, once the last words are final.
    func start(downloadProgress: @escaping @Sendable (Double) -> Void) async throws
        -> AsyncThrowingStream<TranscriptUpdate, any Error>
    func stop() async
}

/// The dictation button's state.
enum DictationState: Equatable {
    case idle
    /// Downloading the language's model, from 0 to 1.
    case downloading(Double)
    case starting
    case listening
    /// Microphone access was refused; the button explains how to allow it.
    case denied
    case unavailable(String)

    var isActive: Bool {
        switch self {
        case .downloading, .starting, .listening: true
        case .idle, .denied, .unavailable: false
        }
    }

    /// What the button tells you when dictation cannot run.
    var explanation: String? {
        switch self {
        case .denied:
            #if os(macOS)
                "Zwei can't use the microphone. Allow it in System Settings → Privacy & Security → Microphone."
            #else
                "Zwei can't use the microphone. Allow it in Settings → Privacy & Security → Microphone."
            #endif
        case .unavailable(let reason): reason
        default: nil
        }
    }
}

/// The Chat composer's text and dictation into it. Dictated words are added to the draft and never sent on their own.
@Observable @MainActor final class Composer {
    var draft = ""
    /// Provisional words not yet final, shown lighter after the draft.
    private(set) var volatileText = ""
    private(set) var dictation: DictationState = .idle

    private let transcriber: any Transcriber
    private var session: Task<Void, Never>?
    private var stopRequested = false

    init(transcriber: any Transcriber) {
        self.transcriber = transcriber
    }

    /// The microphone button: starts listening, or stops it (including during the model download).
    func toggleDictation() {
        if dictation.isActive { stopDictation() } else { startDictation() }
    }

    func stopDictation() {
        guard session != nil, !stopRequested else { return }
        stopRequested = true
        dictation = .idle
        let transcriber = transcriber
        Task { await transcriber.stop() }
    }

    func dismissDictationExplanation() {
        if dictation.explanation != nil { dictation = .idle }
    }

    private func startDictation() {
        guard session == nil else { return }
        stopRequested = false
        volatileText = ""
        dictation = .starting
        let transcriber = transcriber
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.downloaded(fraction) }
        }
        session = Task { [weak self] in
            do {
                let updates = try await transcriber.start(downloadProgress: report)
                guard let self else { return }
                if stopRequested {
                    await transcriber.stop()
                } else {
                    dictation = .listening
                }
                for try await update in updates { apply(update) }
                finish(with: nil)
            } catch {
                self?.finish(with: error)
            }
        }
    }

    private func downloaded(_ fraction: Double) {
        guard !stopRequested, dictation == .starting || dictation.isDownloading else { return }
        dictation = .downloading(min(max(fraction, 0), 1))
    }

    private func apply(_ update: TranscriptUpdate) {
        if update.isFinal {
            volatileText = ""
            append(update.text)
        } else {
            volatileText = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func finish(with error: (any Error)?) {
        append(volatileText)
        volatileText = ""
        session = nil
        switch error {
        case nil: dictation = .idle
        case TranscriberError.microphoneDenied?: dictation = .denied
        case TranscriberError.unsupportedLanguage(let language)?:
            dictation = .unavailable("Dictation isn't available in \(language) on this device.")
        case TranscriberError.unavailable(let reason)?: dictation = .unavailable(reason)
        case let error?: dictation = stopRequested ? .idle : .unavailable(error.localizedDescription)
        }
        stopRequested = false
    }

    private func append(_ text: String) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        if let last = draft.last, !last.isWhitespace { draft += " " }
        draft += words
    }
}

private extension DictationState {
    var isDownloading: Bool {
        if case .downloading = self { true } else { false }
    }
}
