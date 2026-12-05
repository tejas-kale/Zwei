import SwiftUI
import ZweiDomain
import ZweiLocalModel

/// Settings' "Local model" row: names this device's Private model and its size, and offers Download, Cancel and
/// Delete, with progress in bytes and percentage, the reason a download failed with Retry, and the space a Delete freed.
struct LocalModelSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var confirmingDelete = false
    @State private var token = ""
    @State private var hasToken = false
    @State private var replacingToken = false
    @State private var updatingToken = true
    @State private var tokenError: String?

    var body: some View {
        modelSection
        tokenSection
    }

    private var modelSection: some View {
        Section {
            modelDetails
            status
        } footer: {
            Text(PrivateModelProfile.thisDevice.downloadsOnlyOnWiFi
                ? "Private replies run on this device. The model downloads from Hugging Face over Wi-Fi, "
                    + "is checked before use, and stays out of backups."
                : "Private replies run on this device. The model downloads from Hugging Face, "
                    + "is checked before use, and stays out of backups.")
        }
    }

    private var tokenSection: some View {
        Section {
            if hasToken && !replacingToken {
                HStack(spacing: 12) {
                    Label("Token saved", systemImage: "checkmark.circle")
                    Spacer()
                    Menu("Manage") {
                        Button("Replace token…") { replacingToken = true }
                        Button("Remove token", role: .destructive) { updateToken("") }
                    }
                    .accessibilityLabel("Manage Hugging Face token")
                    .fixedSize()
                    .disabled(updatingToken)
                }
            } else {
                tokenEditor
            }
            if let tokenError {
                Label(tokenError, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        } header: {
            Text("Hugging Face")
        } footer: {
            Text("An optional read token uses your account’s download rate limits. Zwei stores it in your Keychain.")
        }
        .task {
            defer { updatingToken = false }
            do {
                hasToken = try await LocalModelSetup.huggingFaceTokenStore.load() != nil
                tokenError = nil
            } catch {
                tokenError = "Couldn’t read the Hugging Face token from the Keychain."
            }
        }
    }

    private var canSaveToken: Bool {
        !updatingToken && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var tokenEditor: some View {
        actionLayout {
            SecureField(replacingToken ? "Replacement token" : "Access token", text: $token, prompt: Text("hf_…"))
                .textFieldStyle(.roundedBorder)
                .onSubmit { if canSaveToken { updateToken(token) } }
            Button("Save") { updateToken(token) }
                .buttonStyle(.borderedProminent)
                .disabled(!canSaveToken)
            if replacingToken {
                Button("Cancel", role: .cancel) {
                    token = ""
                    tokenError = nil
                    replacingToken = false
                }
                .buttonStyle(.bordered)
            }
        }
        .disabled(updatingToken)
    }

    private func updateToken(_ value: String) {
        updatingToken = true
        Task {
            defer { updatingToken = false }
            do {
                try await LocalModelSetup.huggingFaceTokenStore.save(value)
                token = ""
                hasToken = !value.isEmpty
                replacingToken = false
                tokenError = nil
            } catch {
                tokenError = "Couldn’t update the Hugging Face token in the Keychain."
            }
        }
    }

    @ViewBuilder
    private var modelDetails: some View {
        if let bytes = model.localModelState.downloadedBytes {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    modelDescription
                    Spacer(minLength: 0)
                    downloadedActions(bytes: bytes)
                }
                VStack(alignment: .leading, spacing: 8) {
                    modelDescription
                    downloadedActions(bytes: bytes)
                }
            }
            .confirmationDialog(
                "Delete the local model?", isPresented: $confirmingDelete, titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) { model.deleteLocalModel() }
            } message: {
                Text("Private switches off until you download it again (\(Self.format(bytes))).")
            }
        } else {
            modelDescription
        }
    }

    private func downloadedActions(bytes: Int64) -> some View {
        HStack(spacing: 12) {
            Label("Downloaded", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            Menu("Manage") {
                Button("Delete (frees \(Self.format(bytes)))", role: .destructive) { confirmingDelete = true }
            }
            .accessibilityLabel("Manage local model")
            .fixedSize()
        }
    }

    private var modelDescription: some View {
        let repository = model.localModelRepository
        let profile = PrivateModelProfile.all.first { $0.modelID == repository.modelID }
        return Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(profile?.displayName ?? repository.modelID)
                    .font(.headline)
                if let profile {
                    Text("\(profile.quantization) MLX · \(profile.contextMaxTokens.formatted())-token context")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Text(sizeText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        } icon: {
            Image(systemName: "cpu")
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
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
        case .downloaded, .loading, .loaded:
            Text(memoryText).font(.caption).foregroundStyle(.secondary)
        case .failed(let failure):
            Label(failure.message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            recoveryActions
        }
    }

    private var actionLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(spacing: 12))
    }

    private var recoveryActions: some View {
        actionLayout {
            Button("Retry") { model.downloadLocalModel() }
                .buttonStyle(.borderedProminent)
            Button("Discard", role: .destructive) { model.deleteLocalModel() }
                .buttonStyle(.bordered)
        }
        .controlSize(.large)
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
