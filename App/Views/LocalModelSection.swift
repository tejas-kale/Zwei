import SwiftUI
import ZweiDomain
import ZweiLocalModel

/// Settings' "Local model" row: names this device's Private model and its size, and offers Download, Cancel and
/// Delete, with progress in bytes and percentage, the reason a download failed with Retry, and the space a Delete freed.
struct LocalModelSection: View {
    @Environment(AppModel.self) private var model
    @State private var confirmingDelete = false

    var body: some View {
        Section {
            LabeledContent {
                Text(sizeText).foregroundStyle(.secondary).monospacedDigit()
            } label: {
                Label(model.localModelRepository.modelID, systemImage: "cpu")
                    .lineLimit(1).truncationMode(.middle)
            }
            status
        } header: {
            Text("Local model")
        } footer: {
            Text(
                "Private replies run on this model, on this device. It downloads from Hugging Face once"
                    + (PrivateModelProfile.thisDevice.downloadsOnlyOnWiFi ? ", only on Wi-Fi," : "")
                    + " stays out of backups, and is checked before use.")
        }
    }

    @ViewBuilder
    private var status: some View {
        switch model.localModelState {
        case .notDownloaded:
            if let freed = model.localModelFreedBytes {
                Text("Deleted. \(Self.format(freed)) freed.").foregroundStyle(.secondary)
            }
            Button("Download") { model.downloadLocalModel() }
        case .downloading(let progress):
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: progress.fraction)
                Text(
                    "\(Self.format(progress.receivedBytes)) of \(Self.format(progress.totalBytes)) "
                        + "(\(progress.fraction.formatted(.percent.precision(.fractionLength(0)))))"
                )
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Button("Cancel", role: .cancel) { model.cancelLocalModelDownload() }
        case .downloaded(let bytes), .loading(let bytes), .loaded(let bytes):
            Label("Downloaded", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            Text(memoryText).font(.caption).foregroundStyle(.secondary)
            Button("Delete (frees \(Self.format(bytes)))", role: .destructive) { confirmingDelete = true }
                .confirmationDialog(
                    "Delete the local model?", isPresented: $confirmingDelete, titleVisibility: .visible
                ) {
                    Button("Delete", role: .destructive) { model.deleteLocalModel() }
                } message: {
                    Text("Private switches off until you download it again (\(Self.format(bytes))).")
                }
        case .failed(let failure):
            Label(failure.message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            HStack {
                Button("Retry") { model.downloadLocalModel() }
                Button("Discard", role: .destructive) { model.deleteLocalModel() }
            }
        }
    }

    /// The model's size: exact once downloaded or listed, else the size Hugging Face publishes.
    private var sizeText: String {
        if let bytes = model.localModelState.downloadedBytes { return Self.format(bytes) }
        if case .downloading(let progress) = model.localModelState { return Self.format(progress.totalBytes) }
        return "about \(Self.format(model.localModelRepository.approximateBytes))"
    }

    /// Whether the model is in memory: it loads when Private is switched on and unloads when it's switched off, after
    /// 15 minutes without a Private reply (Mac) or when Zwei goes to the background (iPhone).
    private var memoryText: String {
        switch model.localModelState {
        case .loading: "Loading into memory…"
        case .loaded:
            PrivateModelProfile.thisDevice.unloadsInBackground
                ? "In memory. Unloads when Private is off or Zwei goes to the background."
                : "In memory. Unloads when Private is off or after 15 minutes unused."
        default: "Not in memory. Loads when Private is switched on."
        }
    }

    private static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
