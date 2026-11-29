import SwiftUI
import ZweiEngine

/// Unified settings screen for both platforms: setup status and routing fallbacks, connections (Gmail, X), model
/// choices (Mac LM Studio, OpenRouter key and ordered model list), the X posts-read cap, and the audit log.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var lmStudioAddress = ""
    @State private var lmStudioModel = ""
    @State private var key = ""
    @State private var savedKey = false
    @State private var savedMac = false
    @State private var isConnectingX = false

    private var openRouterModelsBinding: Binding<String> {
        Binding(
            get: { model.openRouterModelsText },
            set: { model.updateOpenRouterModels($0) }
        )
    }

    private var gmailClientIDBinding: Binding<String> {
        Binding(
            get: { model.gmailClientIDText },
            set: { model.updateGmailClientID($0) }
        )
    }

    private var xClientIDBinding: Binding<String> {
        Binding(
            get: { model.xClientIDText },
            set: { model.updateXClientID($0) }
        )
    }

    private var xPostsReadCapBinding: Binding<Int> {
        Binding(
            get: { model.xPostsReadCap },
            set: { model.updateXPostsReadCap($0) }
        )
    }

    var body: some View {
        Form {
            setupStatusSection
            gmailSection
            xSection
            MacLMStudioSettingsSection(
                address: $lmStudioAddress, modelName: $lmStudioModel, saved: $savedMac)
            openRouterSection
            auditLogSection
            #if DEBUG
                Section("Debug") {
                    NavigationLink("Email summary compare") { SummaryCompareView() }
                }
            #endif
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .onAppear {
            lmStudioAddress = model.lmStudioAddress
            lmStudioModel = model.lmStudioModel
        }
    }

    // MARK: Setup status

    private var setupStatusSection: some View {
        Section {
            if model.missingSetup.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Everything is set up", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("All routing tiers and tool connections are configured.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(model.missingSetup, id: \.self) { gap in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: gap.affectsRouting ? "exclamationmark.triangle.fill" : "link.badge.plus")
                            .foregroundStyle(gap.affectsRouting ? .orange : .secondary)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(gap.title)
                            Text(gap.fallback)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } header: {
            Text("Setup status")
        } footer: {
            if !model.missingSetup.isEmpty {
                Text("Zwei continues to work predictably with what is configured.")
            }
        }
    }

    // MARK: Connections

    private var gmailSection: some View {
        Section {
            HStack {
                Text("Status")
                Spacer()
                Text(model.isGmailConnected ? "Connected (read-only)" : "Not connected")
                    .foregroundStyle(model.isGmailConnected ? .green : .secondary)
            }
            if model.isGmailConnected {
                Button("Disconnect Gmail", role: .destructive) {
                    Task { await model.disconnectGmail() }
                }
            } else {
                TextField("Google OAuth Client ID", text: gmailClientIDBinding)
                    .autocorrectionDisabled()
                Button {
                    Task { await model.connectGmail(clientID: model.gmailClientIDText) }
                } label: {
                    if model.isConnectingGmail {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Connect Gmail")
                    }
                }
                .disabled(
                    model.isConnectingGmail
                        || model.gmailClientIDText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } header: {
            Text("Connections · Gmail (read-only)")
        } footer: {
            Text(
                "Read-only access (gmail.readonly). Tokens are kept only in the Keychain and sync through iCloud Keychain. Reading email marks the chat P2."
            )
        }
    }

    private var xSection: some View {
        Section {
            HStack {
                Text("Status")
                Spacer()
                Text(model.isXConnected ? "Connected (read-only)" : "Not connected")
                    .foregroundStyle(model.isXConnected ? .green : .secondary)
            }
            TextField("OAuth 2.0 client ID", text: xClientIDBinding)
                .autocorrectionDisabled()
            if model.isXConnected {
                Button("Disconnect X", role: .destructive) {
                    Task { await model.disconnectX() }
                }
            } else {
                Button(isConnectingX ? "Connecting…" : "Connect X") {
                    Task {
                        isConnectingX = true
                        await model.connectX(clientID: model.xClientIDText)
                        isConnectingX = false
                    }
                }
                .disabled(isConnectingX || model.xClientIDText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Stepper(
                "Posts read per request: \(model.xPostsReadCap)",
                value: xPostsReadCapBinding,
                in: 5...100,
                step: 5
            )
        } header: {
            Text("Connections · X (read-only)")
        } footer: {
            Text(
                "Read-only access for recent search, user posts, bookmarks and lists. Zwei cannot post, reply or like. "
                    + "Tokens are kept only in the Keychain and sync through iCloud Keychain."
            )
        }
    }

    // MARK: Models — OpenRouter

    private var openRouterSection: some View {
        Group {
            Section {
                HStack {
                    Text("API key")
                    Spacer()
                    Text(model.isOpenRouterKeyConfigured ? "Saved in Keychain" : "Not set")
                        .foregroundStyle(model.isOpenRouterKeyConfigured ? .green : .secondary)
                }
                SecureField("API key", text: $key)
                HStack {
                    Button("Save key") {
                        Task {
                            await model.setOpenRouterKey(key)
                            key = ""
                            savedKey = true
                        }
                    }
                    .disabled(!model.isReady || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if model.isOpenRouterKeyConfigured {
                        Spacer()
                        Button("Remove key", role: .destructive) {
                            Task {
                                await model.setOpenRouterKey("")
                                savedKey = false
                            }
                        }
                        .disabled(!model.isReady)
                    }
                }
                if savedKey { Text("Saved to the Keychain.").font(.caption).foregroundStyle(.secondary) }
            } header: {
                Text("Models · OpenRouter")
            } footer: {
                Text(
                    "The key is kept only in the Keychain and syncs through iCloud Keychain. Every request requires zero data retention."
                )
            }
            Section {
                TextField("anthropic/claude-sonnet-4.5", text: openRouterModelsBinding, axis: .vertical)
                    .lineLimit(3...8)
                    .autocorrectionDisabled()
            } header: {
                Text("OpenRouter models")
            } footer: {
                Text("One per line, most preferred first. A rate-limited model falls back to the next. Applies after relaunch.")
            }
        }
    }

    // MARK: Audit log

    private var auditLogSection: some View {
        Section {
            NavigationLink("Audit log") { AuditLogView() }
        } header: {
            Text("Audit log")
        } footer: {
            Text(
                "Every model call (classify, chat and summarise) is recorded with tier, provider, zero-retention flag and token counts, with no content. Synced across devices via iCloud."
            )
        }
    }
}

/// Composable Settings section for the Mac's LM Studio address, model and live reachability.
struct MacLMStudioSettingsSection: View {
    @Environment(AppModel.self) private var model
    @Binding var address: String
    @Binding var modelName: String
    @Binding var saved: Bool

    var body: some View {
        Section {
            HStack {
                MacReachabilityBadge(status: model.macReachability)
                Spacer()
                Button("Check now") {
                    Task { await model.checkMacReachability() }
                }
                .disabled(!model.isReady || model.macReachability == .notConfigured)
            }
            TextField(addressPlaceholder, text: $address)
                .autocorrectionDisabled()
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                #endif
            TextField("Model name (e.g. qwen2.5-14b-instruct)", text: $modelName)
                .autocorrectionDisabled()
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                #endif
            Button("Save Mac model") {
                Task {
                    await model.updateLMStudio(address: address, model: modelName)
                    saved = true
                }
            }
            .disabled(!model.isReady)
            if saved { Text("Saved and checked.").font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("Models · Mac (LM Studio)")
        } footer: {
            #if os(macOS)
                Text(
                    "Used for sensitive (P2) chats after on-device, before Private Cloud Compute. Connects locally to LM Studio (\(LMStudio.localDefaultAddress)) by default."
                )
            #else
                Text(
                    "Used for sensitive (P2) chats after on-device, before Private Cloud Compute. Enter your Mac's Tailscale address so the model is never exposed publicly."
                )
            #endif
        }
    }

    private var addressPlaceholder: String {
        #if os(macOS)
            LMStudio.localDefaultAddress
        #else
            "http://mac.ts.net:1234"
        #endif
    }
}
