import SwiftUI

/// OpenRouter's key and model list, and the audit log.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(AppModel.openRouterModelsKey) private var openRouterModels = ""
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
