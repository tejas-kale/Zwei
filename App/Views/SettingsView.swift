import SwiftUI
import ZweiEngine

/// Connections (Gmail, X), OpenRouter's key and model list, Mac LM Studio configuration, and the audit log.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppModel.openRouterModelsKey) private var openRouterModels = ""
    @AppStorage(AppModel.lmStudioAddressKey) private var lmStudioAddress = AppModel.defaultLMStudioAddress
    @AppStorage(AppModel.lmStudioModelKey) private var lmStudioModel = ""
    @AppStorage(AppModel.gmailClientIDKey) private var gmailClientID = ""
    @AppStorage(AppModel.xClientIDKey) private var xClientID = ""
    @AppStorage(AppModel.xPostsReadCapKey) private var xPostsReadCap = XTools.defaultPostsReadCap
    @State private var key = ""
    @State private var savedKey = false
    @State private var savedMac = false
    @State private var isConnectingX = false

    var body: some View {
        Form {
            if !model.missingSetup.isEmpty {
                Section("Not set up") {
                    ForEach(model.missingSetup, id: \.self) { gap in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(gap.title)
                            Text(gap.fallback).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            MacLMStudioSettingsSection(
                address: $lmStudioAddress, modelName: $lmStudioModel, saved: $savedMac)
            Section {
                if model.isGmailConnected {
                    Label("Connected (read-only)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Button("Disconnect Gmail", role: .destructive) {
                        Task { await model.disconnectGmail() }
                    }
                } else {
                    TextField("Google OAuth Client ID", text: $gmailClientID)
                        .autocorrectionDisabled()
                    Button {
                        Task { await model.connectGmail(clientID: gmailClientID) }
                    } label: {
                        if model.isConnectingGmail {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Connect Gmail")
                        }
                    }
                    .disabled(
                        model.isConnectingGmail
                            || gmailClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } header: {
                Text("Gmail")
            } footer: {
                Text(
                    "Read-only access (gmail.readonly). Tokens are kept only in the Keychain and sync through iCloud Keychain. Reading email marks the chat P2."
                )
            }
            Section {
                SecureField("API key", text: $key)
                Button("Save key") {
                    Task {
                        await model.setOpenRouterKey(key)
                        key = ""
                        savedKey = true
                    }
                }
                .disabled(!model.isReady)
                if savedKey { Text("Saved to the Keychain.").foregroundStyle(.secondary) }
            } header: {
                Text("OpenRouter")
            } footer: {
                Text(
                    "The key is kept only in the Keychain and syncs through iCloud Keychain. Every request requires zero data retention."
                )
            }
            Section {
                TextField("anthropic/claude-sonnet-4.5", text: $openRouterModels, axis: .vertical)
                    .lineLimit(3...8)
                    .autocorrectionDisabled()
            } header: {
                Text("OpenRouter models")
            } footer: {
                Text("One per line, most preferred first. A rate-limited model falls back to the next. Applies after relaunch.")
            }
            Section {
                TextField("OAuth 2.0 client ID", text: $xClientID)
                    .autocorrectionDisabled()
                HStack {
                    Text("Status")
                    Spacer()
                    Text(model.isXConnected ? "Connected" : "Not connected")
                        .foregroundStyle(model.isXConnected ? .green : .secondary)
                }
                if model.isXConnected {
                    Button("Disconnect X", role: .destructive) {
                        Task { await model.disconnectX() }
                    }
                } else {
                    Button(isConnectingX ? "Connecting…" : "Connect X") {
                        Task {
                            isConnectingX = true
                            await model.connectX(clientID: xClientID)
                            isConnectingX = false
                        }
                    }
                    .disabled(isConnectingX || xClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Stepper(
                    "Posts read per request: \(xPostsReadCap)",
                    value: $xPostsReadCap,
                    in: 5...100,
                    step: 5
                )
            } header: {
                Text("X (read-only)")
            } footer: {
                Text(
                    "Read-only access for recent search, user posts, bookmarks and lists. Zwei cannot post, reply or like. "
                        + "Tokens are kept only in the Keychain and sync through iCloud Keychain."
                )
            }
            Section {
                NavigationLink("Audit log") { AuditLogView() }
            }
            #if DEBUG
                Section("Debug") {
                    NavigationLink("Email summary compare") { SummaryCompareView() }
                }
            #endif
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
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
            if saved { Text("Saved and checked.").foregroundStyle(.secondary) }
        } header: {
            Text("Mac (LM Studio)")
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
