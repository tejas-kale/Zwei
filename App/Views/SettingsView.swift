import SwiftUI
import ZweiCloud
import ZweiEngine

/// Native Settings UI: tabbed macOS Settings window on Mac, grouped Form on iOS.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var lmStudioAddress = ""
    @State private var lmStudioModel = ""
    @State private var key = ""
    @State private var savedKey = false
    @State private var isConnectingX = false
    @State private var openRouterSearch = ""
    @State private var showingKeyField = false
    @State private var githubToken = ""
    #if DEBUG && os(macOS)
        @State private var showingSummaryCompare = false
    #endif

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
            TabView {
                Tab("Models", systemImage: "cpu") {
                    Form {
                        p2OrderSection
                        localGemmaSection
                        lmStudioSection
                        openRouterSection
                    }
                    .formStyle(.grouped)
                }

                Tab("Connections", systemImage: "link") {
                    Form {
                        gmailSection
                        xSection
                        githubSection
                    }
                    .formStyle(.grouped)
                }

                Tab("Privacy", systemImage: "hand.raised") {
                    VStack(spacing: 0) {
                        iCloudSyncBar
                        Divider()
                        AuditLogView()
                        #if DEBUG
                            Divider()
                            HStack {
                                Link("Documentation", destination: AppModel.docsURL)
                                    .font(.callout)
                                Spacer()
                                Button("Email summary compare…") {
                                    showingSummaryCompare = true
                                }
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                        #endif
                    }
                    #if DEBUG
                        .sheet(isPresented: $showingSummaryCompare) {
                            NavigationStack {
                                SummaryCompareView()
                                    .toolbar { Button("Done") { showingSummaryCompare = false } }
                            }
                            .frame(minWidth: 640, minHeight: 520)
                        }
                    #endif
                }
            }
            .frame(width: 540, height: 520)
            .onAppear(perform: syncLocalFields)
        #else
            Form {
                Section("Models") {
                    NavigationLink {
                        Form { p2OrderSection }
                            .navigationTitle("Private (P2) Order")
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        LabeledContent {
                            Text(model.p2ModelOrder.first?.displayName ?? "")
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } label: {
                            Label("Private (P2) Order", systemImage: "arrow.up.arrow.down")
                        }
                    }

                    NavigationLink {
                        Form { localGemmaSection }
                            .navigationTitle(model.localGemmaSpec.displayName)
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        LabeledContent {
                            localGemmaSummaryView
                        } label: {
                            Label(model.localGemmaSpec.displayName, systemImage: "cpu")
                        }
                    }

                    NavigationLink {
                        Form { lmStudioSection }
                            .navigationTitle("Mac · LM Studio")
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        LabeledContent {
                            MacReachabilityBadge(status: model.macReachability)
                        } label: {
                            Label("Mac · LM Studio", systemImage: "desktopcomputer")
                        }
                    }

                    NavigationLink {
                        Form { openRouterSection }
                            .navigationTitle("OpenRouter")
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        LabeledContent {
                            Text(openRouterSummary)
                                .foregroundStyle(model.isOpenRouterKeyConfigured ? .secondary : ZweiTheme.p2)
                        } label: {
                            Label("OpenRouter", systemImage: "cloud")
                        }
                    }
                }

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

                iCloudSyncSection

                Section("Privacy & Audit") {
                    NavigationLink {
                        AuditLogView()
                    } label: {
                        Label("Audit log", systemImage: "list.bullet.clipboard")
                    }
                    #if DEBUG
                        NavigationLink {
                            SummaryCompareView()
                        } label: {
                            Label("Email summary compare", systemImage: "doc.text.magnifyingglass")
                        }
                    #endif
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
            .onAppear(perform: syncLocalFields)
        #endif
    }

    private func syncLocalFields() {
        lmStudioAddress = model.lmStudioAddress
        lmStudioModel = model.lmStudioModel
        showingKeyField = !model.isOpenRouterKeyConfigured
    }

    #if os(iOS)
        @ViewBuilder
        private var localGemmaSummaryView: some View {
            switch model.localGemmaState {
            case .notDownloaded:
                Text("Not downloaded").foregroundStyle(.secondary)
            case .downloading(let progress):
                Text("\(Int(progress * 100))%").monospacedDigit().foregroundStyle(.secondary)
            case .loading:
                Text("Loading…").foregroundStyle(.secondary)
            case .ready:
                Text("Ready").foregroundStyle(ZweiTheme.green)
            case .failed:
                Text("Error").foregroundStyle(ZweiTheme.p2)
            }
        }

        private var openRouterSummary: String {
            guard model.isOpenRouterKeyConfigured else { return "Not set" }
            let count = model.openRouterModels.count
            return count == 1 ? "1 model" : "\(count) models"
        }

        private func connectionStatusText(_ connected: Bool) -> some View {
            Text(connected ? "Connected" : "Off")
                .foregroundStyle(connected ? ZweiTheme.green : .secondary)
        }
    #endif

    // MARK: Private (P2) Model Order

    private var p2OrderSection: some View {
        Section {
            ForEach(Array(model.p2ModelOrder.enumerated()), id: \.element) { index, step in
                HStack(spacing: 8) {
                    Text("#\(index + 1)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 22, alignment: .leading)
                    Text(step.displayName)
                        .font(.callout)
                        .lineLimit(1)
                    Spacer()
                    if index > 0 {
                        Button("Move up", systemImage: "arrow.up") {
                            Task { await model.moveP2StepUp(step) }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                    }
                    if index + 1 < model.p2ModelOrder.count {
                        Button("Move down", systemImage: "arrow.down") {
                            Task { await model.moveP2StepDown(step) }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                    }
                }
            }
        } header: {
            Text("Private (P2) Model Order")
        } footer: {
            Text("Open (P1) chats use OpenRouter. Private (P2) chats try available models in this order.")
        }
    }

    // MARK: On-Device · Gemma 4

    private var localGemmaSection: some View {
        Section {
            LabeledContent("Model") {
                Text(model.localGemmaSpec.huggingFaceID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            LabeledContent("Status") {
                HStack(spacing: 10) {
                    switch model.localGemmaState {
                    case .notDownloaded:
                        Text("Not downloaded (\(model.localGemmaSpec.approximateSize))")
                            .foregroundStyle(.secondary)
                        Button("Download") {
                            model.downloadLocalGemma()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    case .downloading(let progress):
                        Text("\(Int(progress * 100))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Button("Cancel", role: .cancel) {
                            model.cancelLocalGemmaDownload()
                        }
                        .controlSize(.small)
                    case .loading:
                        ProgressView().controlSize(.small)
                        Text("Loading…").foregroundStyle(.secondary)
                    case .ready:
                        Text("Ready")
                            .foregroundStyle(ZweiTheme.green)
                        Button("Delete", role: .destructive) {
                            Task { await model.deleteLocalGemma() }
                        }
                        .controlSize(.small)
                    case .failed:
                        Text("Failed")
                            .foregroundStyle(ZweiTheme.p2)
                        Button("Retry") {
                            model.downloadLocalGemma()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }

            if case .downloading(let progress) = model.localGemmaState {
                ProgressView(value: progress)
                    .tint(ZweiTheme.accent)
            }

            if case .failed(let message) = model.localGemmaState {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(ZweiTheme.p2)
            }
        } header: {
            Text("On-Device · \(model.localGemmaSpec.displayName)")
        } footer: {
            Text("Runs completely offline via MLX on Apple Silicon. Used first for private P2 chats once downloaded.")
        }
    }

    // MARK: Mac · LM Studio

    private var lmStudioSection: some View {
        Section {
            LabeledContent("Status") {
                HStack(spacing: 10) {
                    MacReachabilityBadge(status: model.macReachability)
                    Button("Check") {
                        Task { await model.checkMacReachability() }
                    }
                    .controlSize(.small)
                    .disabled(!model.isReady || model.macReachability == .notConfigured)
                }
            }

            TextField("Address", text: $lmStudioAddress, prompt: Text(lmStudioAddressPlaceholder))
                .autocorrectionDisabled()
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                #endif

            TextField("Model ID", text: $lmStudioModel, prompt: Text("qwen2.5-14b-instruct"))
                .autocorrectionDisabled()
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                #endif

            HStack {
                Button {
                    Task { await model.fetchLMStudioModels(address: lmStudioAddress) }
                } label: {
                    if model.isFetchingLMStudioModels {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Fetch Models")
                    }
                }
                .disabled(
                    model.isFetchingLMStudioModels
                        || lmStudioAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Spacer()

                Button("Save") {
                    Task { await model.updateLMStudio(address: lmStudioAddress, model: lmStudioModel) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.isReady)
            }

            if !model.lmStudioAvailableModels.isEmpty {
                ForEach(model.lmStudioAvailableModels, id: \.self) { candidate in
                    let isActive = model.lmStudioModel == candidate
                    HStack {
                        Text(candidate)
                            .font(.callout.monospaced())
                            .lineLimit(1)
                        Spacer()
                        if isActive {
                            Text("Active")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                        } else {
                            Button("Select") {
                                lmStudioModel = candidate
                                Task { await model.updateLMStudio(address: lmStudioAddress, model: candidate) }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            if let diagnostic = model.lmStudioDiagnostic {
                Label(diagnostic, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(ZweiTheme.p2)
            }
        } header: {
            Text("Mac · LM Studio")
        } footer: {
            Text("Runs sensitive P2 chats locally on your Mac over localhost or Tailscale.")
        }
    }

    private var lmStudioAddressPlaceholder: String {
        LMStudio.defaultAllowLoopback ? LMStudio.localDefaultAddress : "http://mac.ts.net:1234"
    }

    // MARK: OpenRouter

    private var openRouterSection: some View {
        Section {
            if showingKeyField || !model.isOpenRouterKeyConfigured {
                HStack(spacing: 8) {
                    SecureField("API Key", text: $key, prompt: Text("sk-or-…"))
                    Button("Save") {
                        Task {
                            await model.setOpenRouterKey(key)
                            key = ""
                            savedKey = true
                            showingKeyField = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!model.isReady || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                LabeledContent("API Key") {
                    HStack(spacing: 8) {
                        Text(savedKey ? "Saved in Keychain" : "Stored in Keychain")
                            .foregroundStyle(.secondary)
                        Button("Change") { showingKeyField = true }
                            .controlSize(.small)
                        Button("Remove", role: .destructive) {
                            Task {
                                await model.setOpenRouterKey("")
                                savedKey = false
                                showingKeyField = true
                            }
                        }
                        .controlSize(.small)
                        .disabled(!model.isReady)
                    }
                }
            }

            ForEach(Array(model.openRouterModels.enumerated()), id: \.element) { index, id in
                HStack(spacing: 8) {
                    Text("#\(index + 1)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 22, alignment: .leading)
                    Text(id)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                    Spacer()
                    if index > 0 {
                        Button("Move up", systemImage: "arrow.up") {
                            Task { await model.moveOpenRouterModelUp(id) }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                    }
                    if model.openRouterModels.count > 1 {
                        Button("Remove", systemImage: "minus.circle") {
                            Task { await model.removeOpenRouterModel(id) }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("Add model", text: $openRouterSearch, prompt: Text("Filter or enter provider/model…"))
                    .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                Button {
                    Task { await model.fetchOpenRouterCatalog() }
                } label: {
                    if model.isFetchingOpenRouterModels {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(model.openRouterCatalog.isEmpty ? "Fetch" : "Refresh")
                    }
                }
                .controlSize(.small)
                .disabled(model.isFetchingOpenRouterModels)
            }

            if let error = model.openRouterFetchError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(ZweiTheme.p2)
            }

            if !filteredOpenRouterCatalog.isEmpty {
                ForEach(filteredOpenRouterCatalog.prefix(12)) { entry in
                    let isAdded = model.openRouterModels.contains(entry.id)
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.id)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                            if entry.name != entry.id {
                                Text(entry.name)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        if isAdded {
                            Text("Added")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Button("Add") {
                                Task { await model.addOpenRouterModel(entry.id) }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            } else if !openRouterSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                openRouterSearch.contains("/")
            {
                HStack {
                    Text(openRouterSearch.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Add Custom ID") {
                        let id = openRouterSearch
                        openRouterSearch = ""
                        Task { await model.addOpenRouterModel(id) }
                    }
                    .controlSize(.small)
                }
            }
        } header: {
            Text("OpenRouter")
        } footer: {
            Link("OpenRouter setup guide ↗", destination: AppModel.modelsDocsURL)
        }
    }

    private var filteredOpenRouterCatalog: [OpenRouterModelInfo] {
        let query = openRouterSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.openRouterCatalog }
        return model.openRouterCatalog.filter {
            $0.id.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query)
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

    // MARK: iCloud Sync

    private var iCloudSyncStatusText: String {
        guard AppModel.isCloudSyncEnabled else { return "Disabled (unsigned build)" }
        guard let status = model.cloudSyncStatus else { return "Starting…" }
        if status.lastError != nil { return "Sync error" }
        if status.hasPendingChanges { return "Pending changes" }
        if let synced = status.lastSyncedAt {
            return "Synced \(synced.formatted(date: .omitted, time: .shortened))"
        }
        return "Ready"
    }

    private var iCloudSyncStatusColor: Color {
        guard AppModel.isCloudSyncEnabled, let status = model.cloudSyncStatus else { return .secondary }
        if status.lastError != nil { return ZweiTheme.p2 }
        if status.lastSyncedAt != nil, !status.hasPendingChanges { return ZweiTheme.green }
        return .secondary
    }

    private var iCloudSyncBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Label("iCloud Chat Sync", systemImage: "icloud")
                    .font(.callout.weight(.medium))
                Spacer()
                Text(iCloudSyncStatusText)
                    .font(.caption)
                    .foregroundStyle(iCloudSyncStatusColor)
                if AppModel.isCloudSyncEnabled {
                    Button {
                        Task { await model.syncNow() }
                    } label: {
                        if model.isSyncingNow {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Sync Now")
                        }
                    }
                    .controlSize(.small)
                    .disabled(!model.isReady || model.isSyncingNow)
                }
            }
            if let error = model.cloudSyncStatus?.lastError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(ZweiTheme.p2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var iCloudSyncSection: some View {
        Section {
            LabeledContent("Status") {
                HStack(spacing: 10) {
                    Text(iCloudSyncStatusText)
                        .foregroundStyle(iCloudSyncStatusColor)
                    if AppModel.isCloudSyncEnabled {
                        Button {
                            Task { await model.syncNow() }
                        } label: {
                            if model.isSyncingNow {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("Sync Now")
                            }
                        }
                        .controlSize(.small)
                        .disabled(!model.isReady || model.isSyncingNow)
                    }
                }
            }
            if let error = model.cloudSyncStatus?.lastError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(ZweiTheme.p2)
            }
        } header: {
            Text("iCloud Sync")
        } footer: {
            Text("Chats sync end-to-end encrypted through your private iCloud database.")
        }
    }
}
