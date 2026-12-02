import SwiftUI
import ZweiConnectors
import ZweiDomain
import ZweiEngine

/// Settings groups Connections, Workflows, Gemini, Spend, Memory and Help on both devices.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    var openMemory: () -> Void = {}
    @State private var isConnectingX = false
    @State private var githubToken = ""
    @State private var geminiKey = ""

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
            Section {
                NavigationLink {
                    Form { connectionsSection }.formStyle(.grouped).navigationTitle("Connectors")
                } label: { Label("Connectors", systemImage: "point.3.connected.trianglepath.dotted") }
                NavigationLink {
                    Form { WorkflowsSettingsSection() }.formStyle(.grouped).navigationTitle("Workflows")
                } label: { Label("Workflows", systemImage: "clock.arrow.circlepath") }
                NavigationLink {
                    Form { geminiSection }.formStyle(.grouped).navigationTitle("Gemini")
                } label: { Label("Gemini", systemImage: "sparkles") }
                NavigationLink {
                    SpendView()
                } label: { Label("Spend", systemImage: "chart.bar") }
                Button(action: openMemory) {
                    HStack {
                        Label("Memory", systemImage: "books.vertical")
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
                NavigationLink {
                    Form { workingContextSection }.formStyle(.grouped).navigationTitle("Working context")
                } label: { Label("Working context", systemImage: "text.bubble") }
                NavigationLink {
                    Form { helpSection }.formStyle(.grouped).navigationTitle("Help")
                } label: { Label("Help", systemImage: "questionmark.circle") }
            }
        }
        .formStyle(.grouped)
        #if os(macOS)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        #endif
        .navigationTitle("Settings")
    }

    private var connectionsSection: some View {
        Section("Connectors") {
            NavigationLink {
                Form { gmailSection }.formStyle(.grouped).navigationTitle("Gmail & Calendar")
            } label: {
                LabeledContent {
                    Text(model.isGmailConnected ? "Connected" : "Off").foregroundStyle(.secondary)
                } label: { Label("Gmail & Calendar", systemImage: "envelope") }
            }
            NavigationLink {
                Form { xSection }.formStyle(.grouped).navigationTitle("X")
            } label: {
                LabeledContent {
                    Text(model.isXConnected ? "Connected" : "Off").foregroundStyle(.secondary)
                } label: { Label("X", systemImage: "bubble.left.and.text.bubble.right") }
            }
            NavigationLink {
                Form { githubSection }.formStyle(.grouped).navigationTitle("GitHub")
            } label: {
                LabeledContent {
                    Text(model.isGitHubConnected ? "Connected" : "Off").foregroundStyle(.secondary)
                } label: { Label("GitHub", systemImage: "chevron.left.forwardslash.chevron.right") }
            }
        }
    }

    private var helpSection: some View {
        Section("Help") {
            Link("Zwei guide", destination: AppModel.docsURL)
            Link("Connectors setup", destination: AppModel.connectionsDocsURL)
            Link("Get a Gemini key in AI Studio", destination: AppModel.geminiKeyURL)
        }
    }

    // MARK: Working context

    private var workingContextSection: some View {
        Section {
            Picker(
                "Memory in prompt",
                selection: Binding(get: { model.corePlacement }, set: { model.updateCorePlacement($0) })
            ) {
                Text("In the memory updated entry").tag(CorePlacement.memoryUpdatedEntry)
                Text("In the system text").tag(CorePlacement.systemText)
            }
            LabeledContent("Cache idle after (minutes)") {
                TextField("60", value: Binding(get: { model.cacheIdleMinutes },
                    set: { model.updateCacheIdleMinutes($0) }), format: .number.grouping(.never))
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 80)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
            }
        } header: {
            Text("Working context")
        } footer: {
            Text(
                "Core in the memory updated entry keeps Gemini's cache warm; in the system text it is re-read after "
                    + "every memory update. After this long idle, the next message compacts older context first. "
                    + "Each reply's Brain pop-up shows its cached tokens and cost.")
        }
    }

    // MARK: Gemini

    private var geminiSection: some View {
        Section {
            LabeledContent("Status") {
                HStack(spacing: 10) {
                    if model.hasGeminiKey {
                        Text("Key saved")
                            .foregroundStyle(ZweiTheme.green)
                        Button("Remove", role: .destructive) {
                            Task { await model.setGeminiKey("") }
                        }
                        .controlSize(.small)
                    } else {
                        Text("No key")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if !model.hasGeminiKey {
                HStack(spacing: 8) {
                    SecureField("AI Studio API key", text: $geminiKey, prompt: Text("AIza…"))
                    Button("Save") {
                        let key = geminiKey
                        geminiKey = ""
                        Task { await model.setGeminiKey(key) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(geminiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        } header: {
            Text("Gemini")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("A paid AI Studio key runs every Turn. It stays in your iCloud Keychain.")
            }
        }
    }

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

            if model.isGmailConnected && model.needsGoogleReconsent {
                LabeledContent("Google Calendar") {
                    Button {
                        Task { await model.reconsentGoogle() }
                    } label: {
                        if model.isConnectingGmail {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Re-consent")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(model.isConnectingGmail)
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
            Text("Gmail & Calendar")
        } footer: {
            Text("Gmail read-only and Google Calendar access through your Personal-mode Google Cloud project. Tokens stay in your iCloud Keychain.")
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
            }
        }
    }
}
