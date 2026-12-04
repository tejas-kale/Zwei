import SwiftUI
import ZweiDomain

/// Settings → Spend: this month's estimated Spend against Budget, split by Chat/Workflows/Writer/Routing and by Brain,
/// with a filterable Activity list underneath.
struct SpendView: View {
    @Environment(AppModel.self) private var model

    @State private var budgetInput: String = ""
    @State private var selectedBrain: Brain?
    @State private var selectedConnector: String?
    @State private var selectedWorkflowID: String?
    @State private var failuresOnly: Bool = false

    private var filter: ActivityFilter {
        ActivityFilter(
            brain: selectedBrain,
            connector: selectedConnector,
            workflowID: selectedWorkflowID,
            failuresOnly: failuresOnly
        )
    }

    var body: some View {
        let _ = model.activityRevision
        let summary = model.currentMonthSpendSummary()
        let calls = model.activityCalls(matching: filter)
        let workflows = model.availableWorkflowsInActivity()
        let history = model.monthlyBrainTotals().filter { $0.month != summary.month }

        Form {
            spendOverviewSection(summary: summary)
            categoryBreakdownSection(summary: summary)
            brainBreakdownSection(summary: summary)
            if !history.isEmpty {
                monthlyHistorySection(totals: history)
            }
            activitySection(calls: calls, workflows: workflows)
        }
        #if os(macOS)
            .formStyle(.grouped)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        #endif
        .navigationTitle("Spend & Activity")
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            budgetInput = model.monthlyBudgetText
        }
    }

    // MARK: Spend Overview

    private func spendOverviewSection(summary: SpendSummary) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(SpendFormatter.estimatedUSD(summary.totalEstimatedUSD))
                        .font(.title2.weight(.semibold))
                        .monospacedDigit()
                    if let budget = summary.budgetUSD, budget > 0 {
                        Text("of \(SpendFormatter.budgetUSD(budget)) budget")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(summary.month.key)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if let fraction = summary.fractionOfBudget {
                    let clamped = min(1.0, max(0.0, fraction))
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: clamped)
                            .tint(summary.isAtOrAboveWarningThreshold ? ZweiTheme.p2 : ZweiTheme.accent)
                        Text("\(Int((fraction * 100).rounded()))% of monthly budget")
                            .font(.caption)
                            .foregroundStyle(summary.isAtOrAboveWarningThreshold ? ZweiTheme.p2 : .secondary)
                    }
                }
            }
            .padding(.vertical, 4)

            LabeledContent("Monthly budget (USD)") {
                HStack(spacing: 6) {
                    Text("$")
                        .foregroundStyle(.secondary)
                    TextField("Monthly budget (USD)", text: $budgetInput, prompt: Text("50"))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                        #if os(iOS)
                            .keyboardType(.decimalPad)
                        #endif
                        .onChange(of: budgetInput) { _, newValue in
                            model.updateMonthlyBudget(newValue)
                        }
                }
            }
        } header: {
            Text("This Month")
        } footer: {
            Text(
                "Spend is estimated from tokens × Gemini list prices and is not your AI Studio bill. Zwei posts one notice at 80% of your budget and never pauses, steps down or refuses work."
            )
        }
    }

    // MARK: Breakdowns

    private func categoryBreakdownSection(summary: SpendSummary) -> some View {
        Section("By Area") {
            ForEach(SpendCategory.allCases, id: \.self) { category in
                LabeledContent(category.displayName) {
                    Text(SpendFormatter.estimatedUSD(summary.byCategory[category] ?? 0))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func brainBreakdownSection(summary: SpendSummary) -> some View {
        Section("By Brain") {
            ForEach(Brain.allCases, id: \.self) { brain in
                LabeledContent {
                    if brain == .private {
                        // Private runs on this device: show the work it took off Gemini, at no cost.
                        Text("\((summary.tokensByBrain[brain] ?? 0).formatted()) tokens · \(SpendFormatter.estimatedUSD(0))")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    } else {
                        Text(SpendFormatter.estimatedUSD(summary.byBrain[brain] ?? 0))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(ZweiTheme.brainColor(brain))
                            .frame(width: 8, height: 8)
                        Text(brain.displayName)
                    }
                }
            }
            if summary.routingEstimatedUSD > 0 {
                LabeledContent("Routing (Decision-1)") {
                    Text(SpendFormatter.estimatedUSD(summary.routingEstimatedUSD))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func monthlyHistorySection(totals: [MonthlyBrainTotal]) -> some View {
        Section {
            ForEach(totals) { total in
                LabeledContent {
                    Text(SpendFormatter.estimatedUSD(total.estimatedCostUSD))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } label: {
                    Text("\(total.month.key) · \(total.bucket.displayName)")
                }
            }
        } header: {
            Text("Monthly Totals (Kept Forever)")
        } footer: {
            Text("Individual Calls are kept for 90 days; monthly per-Brain totals are kept forever.")
        }
    }

    // MARK: Activity

    private func activitySection(calls: [ActivityCall], workflows: [(id: String, name: String)]) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Picker("Brain", selection: $selectedBrain) {
                            Text("All Brains").tag(Brain?.none)
                            ForEach(Brain.allCases, id: \.self) { brain in
                                Text(brain.displayName).tag(Brain?.some(brain))
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()

                        Picker("Connector", selection: $selectedConnector) {
                            Text("All Connectors").tag(String?.none)
                            Text("Gmail").tag(String?.some("gmail"))
                            Text("Calendar").tag(String?.some("calendar"))
                            Text("Reminders").tag(String?.some("reminders"))
                            Text("GitHub").tag(String?.some("github"))
                            Text("X").tag(String?.some("x"))
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()

                        if !workflows.isEmpty {
                            Picker("Workflow", selection: $selectedWorkflowID) {
                                Text("All Workflows").tag(String?.none)
                                ForEach(workflows, id: \.id) { wf in
                                    Text(wf.name).tag(String?.some(wf.id))
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                        }

                        Toggle("Failures", isOn: $failuresOnly)
                            .toggleStyle(.button)
                            .controlSize(.small)

                        if !filter.isEmpty {
                            Button("Clear") {
                                selectedBrain = nil
                                selectedConnector = nil
                                selectedWorkflowID = nil
                                failuresOnly = false
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
            .padding(.vertical, 2)

            if calls.isEmpty {
                Text(filter.isEmpty ? "No calls recorded yet." : "No calls match these filters.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(calls) { call in
                    ActivityCallRow(call: call)
                }
            }
        } header: {
            Text("Activity")
        } footer: {
            Text("Calls hold no message or tool content and are untouched by Forget.")
        }
    }
}

/// One row in the Activity list or Turn Calls sheet.
struct ActivityCallRow: View {
    let call: ActivityCall

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                leadingBadge
                Text(call.kind.displayTitle)
                    .font(.callout.weight(.medium))
                Text(call.source.displayName)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(ZweiTheme.canvas, in: Capsule())
                    .overlay(Capsule().stroke(ZweiTheme.border, lineWidth: 1))
                Spacer()
                Text(call.startedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                if let usageText {
                    Text(usageText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                if call.estimatedCostUSD > 0 || call.kind.brain != nil {
                    Text(SpendFormatter.estimatedUSD(call.estimatedCostUSD))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Text(latencyText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                outcomeBadge
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var leadingBadge: some View {
        switch call.kind {
        case .gemini(let brain):
            Circle()
                .fill(ZweiTheme.brainColor(brain))
                .frame(width: 8, height: 8)
        case .privateModel:
            Circle()
                .fill(ZweiTheme.brainColor(.private))
                .frame(width: 8, height: 8)
        case .routing:
            Image(systemName: "arrow.triangle.branch")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .connector:
            Image(systemName: "plug")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var usageText: String? {
        if let input = call.inputTokens, let output = call.outputTokens {
            if let cached = call.cachedTokens, cached > 0 {
                return "\(input.formatted()) in · \(output.formatted()) out (\(cached.formatted()) cached)"
            }
            return "\(input.formatted()) in · \(output.formatted()) out"
        }
        if let quota = call.quotaCost {
            return "\(quota) quota"
        }
        return nil
    }

    private var latencyText: String {
        call.latencyMs < 1000
            ? "\(call.latencyMs) ms"
            : String(format: "%.1f s", Double(call.latencyMs) / 1000.0)
    }

    @ViewBuilder private var outcomeBadge: some View {
        switch call.outcome {
        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(ZweiTheme.green)
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.red)
        }
    }
}

/// Sheet shown from a reply's Brain pop-up ("Show calls") listing every Call recorded for that Turn.
struct TurnCallsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let turnID: EntryID

    var body: some View {
        let calls = model.calls(forTurn: turnID)
        NavigationStack {
            List {
                if calls.isEmpty {
                    Text("No calls recorded for this Turn.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(calls) { call in
                        ActivityCallRow(call: call)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text("Spend values are estimates.").font(.caption).foregroundStyle(.secondary).padding(8)
            }
            .navigationTitle("Turn Calls")
            #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
            .frame(minWidth: 460, minHeight: 320)
        #endif
    }
}
