import SwiftUI
import ZweiConnectors
import ZweiDomain
import ZweiEngine

/// Settings groups Connections, Workflows, Gemini, Spend, Memory and Help. On iPhone it is a list of groups; on the
/// Mac each group is a tab of the app's Settings window (`pane` set), and Memory lives in the main window instead.
struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case connectors, workflows, gemini, localModel, spend, workingContext, help
        var id: String { rawValue }
        var title: String {
            switch self {
            case .connectors: "Connectors"
            case .workflows: "Workflows"
            case .gemini: "Gemini"
            case .localModel: "Local model"
            case .spend: "Spend"
            case .workingContext: "Context"
            case .help: "Help"
            }
        }
        var systemImage: String {
            switch self {
            case .connectors: "point.3.connected.trianglepath.dotted"
            case .workflows: "clock.arrow.circlepath"
            case .gemini: "sparkles"
            case .localModel: "cpu"
            case .spend: "chart.bar"
            case .workingContext: "text.bubble"
            case .help: "questionmark.circle"
            }
        }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    var pane: Pane? = nil
    var openMemory: () -> Void = {}
    @State private var isConnectingX = false
    @State private var githubToken = ""
    @State private var geminiKey = ""
    @State private var googleClientIDDraft = ""
    @State private var editingGoogleClientID = false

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
        if let pane {
            paneView(pane)
        } else {
            groupList
        }
    }

    @ViewBuilder
    private func paneView(_ pane: Pane) -> some View {
        switch pane {
        case .connectors:
            Form {
                gmailSection
                remindersSection
                xSection
                githubSection
            }.formStyle(.grouped)
        case .workflows: Form { WorkflowsSettingsSection() }.formStyle(.grouped)
        case .gemini: Form { geminiSection }.formStyle(.grouped)
        case .localModel: Form { LocalModelSection() }.formStyle(.grouped)
        case .spend: SpendView()
        case .workingContext: Form { workingContextSection }.formStyle(.grouped)
        case .help: Form { helpSection }.formStyle(.grouped)
        }
    }

    private var groupList: some View {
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
                    Form { LocalModelSection() }.formStyle(.grouped).navigationTitle("Local model")
                } label: { Label("Local model", systemImage: "cpu") }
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
                Form { remindersSection }.formStyle(.grouped).navigationTitle("Reminders")
            } label: {
                LabeledContent {
                    Text(remindersStatusText).foregroundStyle(.secondary)
                } label: { Label("Reminders", systemImage: "checklist") }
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
            Link("Create a read token", destination: URL(string: "https://huggingface.co/settings/tokens")!)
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
                TextField("Cache idle after (minutes)", value: Binding(get: { model.cacheIdleMinutes },
                    set: { model.updateCacheIdleMinutes($0) }), format: .number.grouping(.never), prompt: Text("60"))
                    .labelsHidden()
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
            ForEach(model.googleConnections) { connection in
                LabeledContent(connection.email ?? "Existing Google account") {
                    HStack(spacing: 10) {
                        if connection.needsReconsent && connection.email != nil {
                            Button("Update access") { Task { await model.reconsentGoogle(connection) } }
                        }
                        Button("Disconnect", role: .destructive) {
                            Task { await model.disconnectGmail(connection) }
                        }
                    }
                    .controlSize(.small)
                    .disabled(model.isConnectingGmail)
                }
            }

            if !hasGoogleClientID || editingGoogleClientID {
                TextField("OAuth Client ID", text: $googleClientIDDraft, prompt: Text("Google OAuth Client ID"))
                    .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                    .disabled(model.isConnectingGmail)
            }

            if editingGoogleClientID {
                HStack(spacing: 12) {
                    Button("Save Client ID") {
                        model.updateGmailClientID(trimmedGoogleClientIDDraft)
                        finishEditingGoogleClientID()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(trimmedGoogleClientIDDraft.isEmpty || model.isConnectingGmail)
                    Button("Cancel", role: .cancel, action: finishEditingGoogleClientID)
                        .buttonStyle(.bordered)
                }
            } else {
                HStack(spacing: 12) {
                    Button(model.googleConnections.isEmpty ? "Connect Google Account" : "Add Google Account") {
                        let clientID = hasGoogleClientID ? model.gmailClientIDText : trimmedGoogleClientIDDraft
                        Task { await model.connectGmail(clientID: clientID) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!hasGoogleClientID && trimmedGoogleClientIDDraft.isEmpty)
                    if hasGoogleClientID {
                        Button("Change Client ID…") {
                            googleClientIDDraft = model.gmailClientIDText
                            editingGoogleClientID = true
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .disabled(model.isConnectingGmail)
            }
        } header: {
            Text("Gmail & Calendar")
        } footer: {
            Text("Workflows read all connected Google accounts unless you specify an account. Tokens stay in your iCloud Keychain.")
        }
    }

    private var hasGoogleClientID: Bool {
        !model.gmailClientIDText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var trimmedGoogleClientIDDraft: String {
        googleClientIDDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func finishEditingGoogleClientID() {
        googleClientIDDraft = ""
        editingGoogleClientID = false
    }

    private var remindersStatusText: String {
        switch model.remindersAccess {
        case .connected: "Connected"
        case .notConnected: "Off"
        case .denied: "Access denied"
        case .revoked: "Access revoked"
        }
    }

    private var remindersSection: some View {
        Section {
            LabeledContent("Status") {
                HStack(spacing: 10) {
                    switch model.remindersAccess {
                    case .connected:
                        Text("Connected")
                            .foregroundStyle(ZweiTheme.green)
                        Button("Disconnect", role: .destructive) {
                            model.disconnectReminders()
                        }
                        .controlSize(.small)
                    case .notConnected:
                        Text("Not connected")
                            .foregroundStyle(.secondary)
                        Button {
                            Task { await model.connectReminders() }
                        } label: {
                            if model.isConnectingReminders {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("Connect")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(model.isConnectingReminders)
                    case .denied, .revoked:
                        Text(model.remindersAccess == .denied ? "Access denied" : "Access revoked")
                            .foregroundStyle(.red)
                        Button("Open System Settings") {
                            openURL(EventKitRemindersClient.systemSettingsURL)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        if model.remindersAccess == .revoked {
                            Button("Disconnect", role: .destructive) {
                                model.disconnectReminders()
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
            if model.remindersAccess == .connected {
                Picker(
                    "Zwei list",
                    selection: Binding(
                        get: { model.remindersZweiListID ?? "" },
                        set: { id in
                            if let list = model.remindersLists.first(where: { $0.id == id }) {
                                model.updateRemindersZweiList(list)
                            }
                        })
                ) {
                    if !model.remindersLists.contains(where: { $0.id == model.remindersZweiListID }) {
                        Text(AppModel.savedRemindersZweiListTitle).tag(model.remindersZweiListID ?? "")
                    }
                    ForEach(model.remindersLists) { list in
                        Text(list.accountTitle.isEmpty ? list.title : "\(list.title) (\(list.accountTitle))").tag(list.id)
                    }
                }
                DatePicker(
                    "Default nudge time",
                    selection: Binding(
                        get: { Self.time(ofMinutes: model.remindersNudgeMinutes) },
                        set: { model.updateRemindersNudgeMinutes(Self.minutes(of: $0)) }),
                    displayedComponents: .hourAndMinute
                )
            }
        } header: {
            Text("Reminders")
        } footer: {
            switch model.remindersAccess {
            case .denied, .revoked:
                Text("Zwei needs full access to Reminders. Turn it on for Zwei in System Settings → Privacy & Security → Reminders, then come back here.")
            case .connected:
                Text("Zwei reads every Apple Reminders list on this device and sets Reminders in the Zwei list unless you name another. A Reminder with a date but no time is due at the default nudge time.")
            case .notConnected:
                Text("Zwei reads every Apple Reminders list on this device. It asks for full Reminders access when you connect, and makes a Zwei list in iCloud Reminders if there is none.")
            }
        }
        .onAppear { model.refreshRemindersAccess() }
        .task(id: model.remindersAccess) { await model.refreshRemindersLists() }
    }

    /// Today at `minutes` after midnight, for the nudge time picker.
    private static func time(ofMinutes minutes: Int) -> Date {
        Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
    }

    private static func minutes(of date: Date) -> Int {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (parts.hour ?? 9) * 60 + (parts.minute ?? 0)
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
                TextField("Posts per request", value: xPostsReadCapBinding, format: .number, prompt: Text("10"))
                    .labelsHidden()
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

#if os(macOS)
    /// The Mac's Settings window (Zwei ▸ Settings…, ⌘,): one tab per Settings group.
    struct MacSettingsView: View {
        @AppStorage("settingsPane") private var selection: SettingsView.Pane = .connectors

        var body: some View {
            TabView(selection: $selection) {
                ForEach(SettingsView.Pane.allCases) { pane in
                    SettingsView(pane: pane)
                        .tabItem { Label(pane.title, systemImage: pane.systemImage) }
                        .tag(pane)
                }
            }
            .frame(width: 640, height: 560)
        }
    }
#endif
