import SwiftUI

/// Connections (Gmail), OpenRouter's key and model list, and the audit log.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppModel.openRouterModelsKey) private var openRouterModels = ""
    @AppStorage(AppModel.gmailClientIDKey) private var gmailClientID = ""
    @State private var key = ""
    @State private var savedKey = false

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
                NavigationLink("Audit log") { AuditLogView() }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
    }
}
