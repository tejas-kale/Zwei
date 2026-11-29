import SwiftUI
import ZweiEngine

/// OpenRouter's key and model list, X connection and read cap, and the audit log.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppModel.openRouterModelsKey) private var openRouterModels = ""
    @AppStorage(AppModel.xClientIDKey) private var xClientID = ""
    @AppStorage(AppModel.xPostsReadCapKey) private var xPostsReadCap = XTools.defaultPostsReadCap
    @State private var key = ""
    @State private var savedKey = false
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
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
    }
}
