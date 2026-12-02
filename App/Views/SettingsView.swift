import SwiftUI
import ZweiEngine

/// Native Settings UI: the macOS Settings window on Mac, a grouped Form on iOS. Connections only for now.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var isConnectingX = false
    @State private var githubToken = ""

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
        #if os(macOS)
            Form {
                gmailSection
                xSection
                githubSection
            }
            .formStyle(.grouped)
            .frame(width: 540, height: 520)
        #else
            Form {
                Section {
                    NavigationLink {
                        Form { gmailSection }
                            .navigationTitle("Gmail")
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        LabeledContent {
                            connectionStatusText(model.isGmailConnected)
                        } label: {
                            Label("Gmail", systemImage: "envelope")
                        }
                    }

                    NavigationLink {
                        Form { xSection }
                            .navigationTitle("X")
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        LabeledContent {
                            connectionStatusText(model.isXConnected)
                        } label: {
                            Label("X", systemImage: "bubble.left.and.text.bubble.right")
                        }
                    }

                    NavigationLink {
                        Form { githubSection }
                            .navigationTitle("GitHub")
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        LabeledContent {
                            connectionStatusText(model.isGitHubConnected)
                        } label: {
                            Label("GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
                        }
                    }
                } header: {
                    Text("Connections")
                } footer: {
                    Link("Connections setup guide ↗", destination: AppModel.connectionsDocsURL)
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Link(destination: AppModel.docsURL) {
                        Label("Docs", systemImage: "book")
                    }
                }
            }
        #endif
    }

    #if os(iOS)
        private func connectionStatusText(_ connected: Bool) -> some View {
            Text(connected ? "Connected" : "Off")
                .foregroundStyle(connected ? ZweiTheme.green : .secondary)
        }
    #endif

    // MARK: Connections

    private var gmailSection: some View {
        Section {
            LabeledContent("Status") {
                HStack(spacing: 10) {
                    if model.isGmailConnected {
                        Text("Connected")
                            .foregroundStyle(ZweiTheme.green)
                        Button("Disconnect", role: .destructive) {
                            Task { await model.disconnectGmail() }
                        }
                        .controlSize(.small)
                    } else {
                        Text("Not connected")
                            .foregroundStyle(.secondary)
                        Button {
                            Task { await model.connectGmail(clientID: model.gmailClientIDText) }
                        } label: {
                            if model.isConnectingGmail {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("Connect")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(
                            model.isConnectingGmail
                                || model.gmailClientIDText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }

            if !model.isGmailConnected {
                TextField("OAuth Client ID", text: gmailClientIDBinding, prompt: Text("Google OAuth Client ID"))
                    .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
            }
        } header: {
            Text("Gmail")
        } footer: {
            Text("Read-only access. Tokens stay in your iCloud Keychain.")
        }
    }

    private var xSection: some View {
        Section {
            LabeledContent("Status") {
                HStack(spacing: 10) {
                    if model.isXConnected {
                        Text("Connected")
                            .foregroundStyle(ZweiTheme.green)
                        Button("Disconnect", role: .destructive) {
                            Task { await model.disconnectX() }
                        }
                        .controlSize(.small)
                    } else {
                        Text("Not connected")
                            .foregroundStyle(.secondary)
                        Button(isConnectingX ? "Connecting…" : "Connect") {
                            Task {
                                isConnectingX = true
                                await model.connectX(clientID: model.xClientIDText)
                                isConnectingX = false
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(
                            isConnectingX || model.xClientIDText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }

            if !model.isXConnected {
                TextField("OAuth Client ID", text: xClientIDBinding, prompt: Text("X OAuth 2.0 Client ID"))
                    .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
            }

            LabeledContent("Posts per request") {
                TextField("10", value: xPostsReadCapBinding, format: .number)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 64)
                    #if os(iOS)
                        .keyboardType(.numberPad)
                    #endif
            }
        } header: {
            Text("X")
        } footer: {
            Text("Read-only access. Tokens stay in your iCloud Keychain.")
        }
    }

    private var githubSection: some View {
        Section {
            LabeledContent("Status") {
                HStack(spacing: 10) {
                    if model.isGitHubConnected {
                        Text("Connected")
                            .foregroundStyle(ZweiTheme.green)
                        Button("Disconnect", role: .destructive) {
                            Task { await model.disconnectGitHub() }
                        }
                        .controlSize(.small)
                    } else {
                        Text("Not connected")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !model.isGitHubConnected {
                HStack(spacing: 8) {
                    SecureField(
                        "Personal Access Token", text: $githubToken, prompt: Text("github_pat_… or ghp_…"))
                    Button("Save") {
                        let token = githubToken
                        githubToken = ""
                        Task { await model.setGitHubToken(token) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(githubToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        } header: {
            Text("GitHub")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("Personal Access Token synced through your iCloud Keychain. Zwei only performs read-only requests.")
                Link("Connections setup guide ↗", destination: AppModel.connectionsDocsURL)
            }
        }
    }
}
