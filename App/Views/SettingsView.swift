import SwiftUI
import ZweiEngine

/// Warm Claude-inspired Settings screen with card layout, live LM Studio model discovery, searchable OpenRouter
/// catalog, compact connected apps, and audit log.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var lmStudioAddress = ""
    @State private var lmStudioModel = ""
    @State private var key = ""
    @State private var savedKey = false
    @State private var isConnectingX = false
    @State private var openRouterSearch = ""
    @State private var customOpenRouterModel = ""
    @State private var showingKeyField = false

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
        ScrollView {
            VStack(spacing: 16) {
                MacLMStudioSettingsCard(
                    address: $lmStudioAddress, modelName: $lmStudioModel)
                openRouterCard
                connectionsCard
                auditCard
            }
            .frame(maxWidth: ZweiTheme.settingsMaxWidth)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
        }
        .background(ZweiTheme.canvas)
        .navigationTitle("Settings")
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Link(destination: AppModel.docsURL) {
                    Label("Docs", systemImage: "arrow.up.right.square")
                        .font(.callout.weight(.medium))
                }
            }
        }
        .onAppear {
            lmStudioAddress = model.lmStudioAddress
            lmStudioModel = model.lmStudioModel
            showingKeyField = !model.isOpenRouterKeyConfigured
        }
    }

    // MARK: OpenRouter

    private var openRouterCard: some View {
        SettingsCard(title: "OpenRouter") {
            HStack(spacing: 8) {
                Text(model.isOpenRouterKeyConfigured ? "Key saved" : "Key not set")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(model.isOpenRouterKeyConfigured ? ZweiTheme.green : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        model.isOpenRouterKeyConfigured ? ZweiTheme.green.opacity(0.12) : Color.secondary.opacity(0.1),
                        in: .capsule)
                Link("Guide ↗", destination: AppModel.modelsDocsURL)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ZweiTheme.accent)
            }
        } content: {
            if showingKeyField || !model.isOpenRouterKeyConfigured {
                HStack(spacing: 8) {
                    SecureField("sk-or-…", text: $key)
                        .textFieldStyle(.plain)
                        .font(.callout.monospaced())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(ZweiTheme.canvas, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(ZweiTheme.borderStrong, lineWidth: 1))
                    Button("Save key") {
                        Task {
                            await model.setOpenRouterKey(key)
                            key = ""
                            savedKey = true
                            showingKeyField = false
                        }
                    }
                    .buttonStyle(WarmButtonStyle(prominent: true))
                    .disabled(!model.isReady || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                HStack {
                    Text(savedKey ? "API key saved in Keychain." : "API key stored in Keychain.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Change") { showingKeyField = true }
                        .buttonStyle(WarmButtonStyle())
                    Button("Remove", role: .destructive) {
                        Task {
                            await model.setOpenRouterKey("")
                            savedKey = false
                            showingKeyField = true
                        }
                    }
                    .buttonStyle(WarmButtonStyle())
                    .disabled(!model.isReady)
                }
            }

            // Active ordered model list (live, no relaunch)
            VStack(spacing: 0) {
                ForEach(Array(model.openRouterModels.enumerated()), id: \.element) { index, id in
                    if index > 0 { Divider().overlay(ZweiTheme.border) }
                    HStack(spacing: 8) {
                        Text(id)
                            .font(.callout.monospaced())
                            .lineLimit(1)
                        Spacer()
                        if index > 0 {
                            Button("Move up", systemImage: "arrow.up") {
                                Task { await model.moveOpenRouterModelUp(id) }
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                        }
                        if model.openRouterModels.count > 1 {
                            Button("Remove", systemImage: "minus.circle") {
                                Task { await model.removeOpenRouterModel(id) }
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                        }
                        Text("#\(index + 1)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(ZweiTheme.accent, in: .capsule)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(ZweiTheme.accent.opacity(0.08))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(ZweiTheme.border, lineWidth: 1))

            // Filter & browse OpenRouter catalog
            HStack(spacing: 8) {
                TextField("Filter or add OpenRouter model…", text: $openRouterSearch)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(ZweiTheme.canvas, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(ZweiTheme.borderStrong, lineWidth: 1))
                Button {
                    Task { await model.fetchOpenRouterCatalog() }
                } label: {
                    if model.isFetchingOpenRouterModels {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(model.openRouterCatalog.isEmpty ? "Fetch" : "Refresh")
                    }
                }
                .buttonStyle(WarmButtonStyle())
                .disabled(model.isFetchingOpenRouterModels)
            }

            if let error = model.openRouterFetchError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(ZweiTheme.p2)
            }

            if !filteredOpenRouterCatalog.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(filteredOpenRouterCatalog.prefix(12).enumerated()), id: \.element.id) { idx, entry in
                        let isAdded = model.openRouterModels.contains(entry.id)
                        if idx > 0 { Divider().overlay(ZweiTheme.border) }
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
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(ZweiTheme.accent)
                            } else {
                                Button("+ Add") {
                                    Task { await model.addOpenRouterModel(entry.id) }
                                }
                                .buttonStyle(WarmButtonStyle())
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(ZweiTheme.canvas)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(ZweiTheme.border, lineWidth: 1))
            } else if !openRouterSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                openRouterSearch.contains("/")
            {
                HStack {
                    Text(openRouterSearch.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("+ Add custom ID") {
                        let id = openRouterSearch
                        openRouterSearch = ""
                        Task { await model.addOpenRouterModel(id) }
                    }
                    .buttonStyle(WarmButtonStyle())
                }
            }
        }
    }

    private var filteredOpenRouterCatalog: [OpenRouterModelInfo] {
        let query = openRouterSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.openRouterCatalog }
        return model.openRouterCatalog.filter {
            $0.id.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query)
        }
    }

    // MARK: Connected apps

    private var connectionsCard: some View {
        SettingsCard(title: "Connected apps") {
            Link("Setup guide ↗", destination: AppModel.connectionsDocsURL)
                .font(.caption.weight(.medium))
                .foregroundStyle(ZweiTheme.accent)
        } content: {
            // Gmail
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    HStack(spacing: 6) {
                        Text("Gmail").font(.callout.weight(.medium))
                        Text("· Read-only").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.isGmailConnected {
                        Text("Connected")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ZweiTheme.green)
                        Button("Disconnect", role: .destructive) {
                            Task { await model.disconnectGmail() }
                        }
                        .buttonStyle(WarmButtonStyle())
                    } else {
                        Button {
                            Task { await model.connectGmail(clientID: model.gmailClientIDText) }
                        } label: {
                            if model.isConnectingGmail {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("Connect")
                            }
                        }
                        .buttonStyle(WarmButtonStyle(prominent: true))
                        .disabled(
                            model.isConnectingGmail
                                || model.gmailClientIDText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                if !model.isGmailConnected {
                    TextField("Google OAuth Client ID", text: gmailClientIDBinding)
                        .textFieldStyle(.plain)
                        .font(.caption.monospaced())
                        .autocorrectionDisabled()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(ZweiTheme.canvas, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(ZweiTheme.borderStrong, lineWidth: 1))
                }
            }

            Divider().overlay(ZweiTheme.border)

            // X
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    HStack(spacing: 6) {
                        Text("X").font(.callout.weight(.medium))
                        Text("· Read-only").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.isXConnected {
                        Text("Connected")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ZweiTheme.green)
                        Button("Disconnect", role: .destructive) {
                            Task { await model.disconnectX() }
                        }
                        .buttonStyle(WarmButtonStyle())
                    } else {
                        Button(isConnectingX ? "Connecting…" : "Connect") {
                            Task {
                                isConnectingX = true
                                await model.connectX(clientID: model.xClientIDText)
                                isConnectingX = false
                            }
                        }
                        .buttonStyle(WarmButtonStyle(prominent: true))
                        .disabled(
                            isConnectingX || model.xClientIDText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                if !model.isXConnected {
                    TextField("X OAuth 2.0 Client ID", text: xClientIDBinding)
                        .textFieldStyle(.plain)
                        .font(.caption.monospaced())
                        .autocorrectionDisabled()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(ZweiTheme.canvas, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(ZweiTheme.borderStrong, lineWidth: 1))
                }
                Stepper(
                    "Posts per request: \(model.xPostsReadCap)",
                    value: xPostsReadCapBinding,
                    in: 5...100,
                    step: 5
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Audit & Debug

    private var auditCard: some View {
        SettingsCard(title: "Privacy & audit") {
            EmptyView()
        } content: {
            NavigationLink {
                AuditLogView()
            } label: {
                HStack {
                    Text("Audit log").font(.callout)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)

            #if DEBUG
                Divider().overlay(ZweiTheme.border)
                NavigationLink {
                    SummaryCompareView()
                } label: {
                    HStack {
                        Text("Email summary compare (Debug)").font(.callout)
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            #endif
        }
    }
}

/// Settings card for the Mac's LM Studio address, live model discovery, and reachability diagnostics.
struct MacLMStudioSettingsCard: View {
    @Environment(AppModel.self) private var model
    @Binding var address: String
    @Binding var modelName: String

    var body: some View {
        SettingsCard(title: "Mac · LM Studio") {
            HStack(spacing: 8) {
                MacReachabilityBadge(status: model.macReachability)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        model.macReachability == .reachable
                            ? ZweiTheme.green.opacity(0.12) : Color.secondary.opacity(0.1),
                        in: .capsule)
                Button("Check") {
                    Task { await model.checkMacReachability() }
                }
                .buttonStyle(WarmButtonStyle())
                .disabled(!model.isReady || model.macReachability == .notConfigured)
            }
        } content: {
            if let diagnostic = model.lmStudioDiagnostic {
                Label(diagnostic, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(ZweiTheme.p2)
            }

            HStack(spacing: 8) {
                TextField(addressPlaceholder, text: $address)
                    .textFieldStyle(.plain)
                    .font(.callout.monospaced())
                    .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    #endif
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(ZweiTheme.canvas, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(ZweiTheme.borderStrong, lineWidth: 1))
                Button {
                    Task { await model.fetchLMStudioModels(address: address) }
                } label: {
                    if model.isFetchingLMStudioModels {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Fetch models")
                    }
                }
                .buttonStyle(WarmButtonStyle())
                .disabled(
                    model.isFetchingLMStudioModels
                        || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !model.lmStudioAvailableModels.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(model.lmStudioAvailableModels.enumerated()), id: \.element) { idx, candidate in
                        let isActive = model.lmStudioModel == candidate
                        if idx > 0 { Divider().overlay(ZweiTheme.border) }
                        Button {
                            modelName = candidate
                            Task { await model.updateLMStudio(address: address, model: candidate) }
                        } label: {
                            HStack {
                                Text(candidate)
                                    .font(.callout.monospaced())
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                Text(isActive ? "Active" : "Select")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(isActive ? .white : .secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        isActive ? ZweiTheme.accent : ZweiTheme.surface,
                                        in: .capsule)
                                    .overlay(
                                        Capsule().stroke(
                                            isActive ? Color.clear : ZweiTheme.border, lineWidth: 1))
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .background(isActive ? ZweiTheme.accent.opacity(0.10) : ZweiTheme.canvas)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(ZweiTheme.border, lineWidth: 1))
            }

            HStack(spacing: 8) {
                TextField("Model ID (e.g. qwen2.5-14b-instruct)", text: $modelName)
                    .textFieldStyle(.plain)
                    .font(.callout.monospaced())
                    .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(ZweiTheme.canvas, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(ZweiTheme.borderStrong, lineWidth: 1))
                Button("Save") {
                    Task { await model.updateLMStudio(address: address, model: modelName) }
                }
                .buttonStyle(WarmButtonStyle(prominent: true))
                .disabled(!model.isReady)
            }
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

/// Reusable elevated warm card matching the Settings mockup.
private struct SettingsCard<Accessory: View, Content: View>: View {
    let title: String
    @ViewBuilder let accessory: () -> Accessory
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                accessory()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)

            Divider().overlay(ZweiTheme.border)

            VStack(alignment: .leading, spacing: 11) {
                content()
            }
            .padding(14)
        }
        .background(ZweiTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ZweiTheme.border, lineWidth: 1))
    }
}

/// Subtle warm bordered or terracotta prominent button style for Settings cards.
private struct WarmButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.caption.weight(.medium))
            .foregroundStyle(prominent ? Color.white : Color.primary)
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(
                prominent ? ZweiTheme.accent : ZweiTheme.surface,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(prominent ? Color.clear : ZweiTheme.borderStrong, lineWidth: 1)
            )
            .opacity(configuration.isPressed ? 0.82 : 1)
    }
}
