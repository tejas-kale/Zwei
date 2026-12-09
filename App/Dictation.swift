import Foundation
import Observation

/// Text heard so far. A volatile update is the whole provisional tail and replaces the previous one; a final update
/// is settled text to add to the draft.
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
    /// then starts listening. Throws `CancellationError` without opening the microphone if the calling task is
    /// cancelled first. The stream ends after `stop()`, once the last words are final.
    func start(downloadProgress: @escaping @Sendable (Double) -> Void) async throws
        -> AsyncThrowingStream<TranscriptUpdate, any Error>
    /// Stops listening and releases the microphone. Safe to call when not listening.
    func stop() async
}

/// Turns range-stamped recogniser results into `TranscriptUpdate`s. A result replaces only the provisional text
/// whose audio it overlaps, so provisional words from other ranges survive.
struct TranscriptReconciler {
    struct Segment: Equatable {
        let start: Double
        let end: Double
        let text: String
    }

    private(set) var volatileSegments: [Segment] = []

    /// The updates to emit for one result covering `start..<end` seconds of audio.
    mutating func receive(_ text: String, start: Double, end: Double, isFinal: Bool) -> [TranscriptUpdate] {
        volatileSegments.removeAll { $0.start < end && start < $0.end }
        var updates: [TranscriptUpdate] = []
        if isFinal {
            updates.append(TranscriptUpdate(text: text, isFinal: true))
        } else {
            volatileSegments.append(Segment(start: start, end: end, text: text))
            volatileSegments.sort { $0.start < $1.start }
        }
        updates.append(TranscriptUpdate(text: volatileText, isFinal: false))
        return updates
    }

    var volatileText: String {
        volatileSegments.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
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
    /// Identifies the current session; updates from an older one (cancelled, or detached by Send) are ignored.
    private var generation = 0
    private var stopRequested = false

    init(transcriber: any Transcriber) {
        self.transcriber = transcriber
    }

    /// The microphone button: starts listening, or stops it (including during the model download).
    func toggleDictation() {
        if dictation.isActive { stopDictation() } else { startDictation() }
    }

    /// Stops listening. Once listening, the last words still arrive and are kept; before that, the start is cancelled
    /// and the microphone never opens.
    func stopDictation() {
        guard session != nil, !stopRequested else { return }
        if dictation == .listening {
            stopRequested = true
            dictation = .idle
            let transcriber = transcriber
            Task { await transcriber.stop() }
        } else {
            detach()
        }
    }

    /// The text to send: the draft with any provisional words as shown. Clears the composer and ends dictation, so
    /// late results cannot land in the next message.
    func takeDraft() -> String {
        var text = draft
        Self.append(volatileText, to: &text)
        draft = ""
        volatileText = ""
        detach()
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func dismissDictationExplanation() {
        if dictation.explanation != nil { dictation = .idle }
    }

    /// Ends the current session and ignores whatever it still reports.
    private func detach() {
        guard let session else { return }
        session.cancel()
        self.session = nil
        generation += 1
        stopRequested = false
        volatileText = ""
        if dictation.isActive { dictation = .idle }
        let transcriber = transcriber
        Task { await transcriber.stop() }
    }

    private func startDictation() {
        guard session == nil else { return }
        generation += 1
        let current = generation
        stopRequested = false
        volatileText = ""
        dictation = .starting
        let transcriber = transcriber
        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.updateDownloadProgress(fraction, generation: current) }
        }
        session = Task { [weak self] in
            do {
                let updates = try await transcriber.start(downloadProgress: report)
                guard let self, generation == current, !Task.isCancelled else {
                    await transcriber.stop()
                    return
                }
                dictation = .listening
                for try await update in updates {
                    guard generation == current else { break }
                    apply(update)
                }
                finish(with: nil, generation: current)
            } catch {
                guard let self, generation == current else { return }
                await transcriber.stop()
                finish(with: error, generation: current)
            }
        }
    }

    private func updateDownloadProgress(_ fraction: Double, generation current: Int) {
        guard generation == current, dictation == .starting || dictation.isDownloading else { return }
        dictation = .downloading(min(max(fraction, 0), 1))
    }

    private func apply(_ update: TranscriptUpdate) {
        if update.isFinal {
            // A transcriber with other provisional words left re-sends them as the next volatile update.
            volatileText = ""
            Self.append(update.text, to: &draft)
        } else {
            volatileText = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func finish(with error: (any Error)?, generation current: Int) {
        guard generation == current else { return }
        Self.append(volatileText, to: &draft)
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

    private static func append(_ text: String, to draft: inout String) {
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
