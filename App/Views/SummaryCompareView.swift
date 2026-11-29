import SwiftUI
import UniformTypeIdentifiers
import ZweiDomain
import ZweiEngine

/// Debug screen for comparing on-device and Private Cloud Compute email summaries side by side,
/// rating each summary, viewing the running tally, and exporting content-free ratings.
struct SummaryCompareView: View {
    @Environment(AppModel.self) private var model
    @State private var emails: [GmailMessageSummary] = []
    @State private var isLoadingEmails = false
    @State private var emailLoadError: String?

    @State private var selectedSummary: GmailMessageSummary?
    @State private var selectedEmail: GmailMessage?
    @State private var isLoadingMessage = false

    @State private var results: [SummaryTarget: EmailSummaryResult] = [:]
    @State private var runningTargets: Set<SummaryTarget> = []

    @State private var ratings: [SummaryRatingRecord] = []
    @State private var draftRating: [SummaryTarget: SummaryRatingValue] = [:]
    @State private var draftNote: [SummaryTarget: String] = [:]
    @State private var savedTargets: Set<SummaryTarget> = []

    private var tally: SummaryTally { SummaryTally.compute(from: ratings) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                tallySection
                Divider()
                recentEmailsSection
                if selectedSummary != nil {
                    Divider()
                    comparisonSection
                }
            }
            .padding()
        }
        .navigationTitle("Email summary compare")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await loadRecentEmails() }
                }
                .disabled(isLoadingEmails)
            }
            ToolbarItem(placement: .secondaryAction) {
                ShareLink(
                    item: SummaryRatingsExportFile(records: ratings),
                    preview: SharePreview("Zwei summary ratings (no email content)", image: Image(systemName: "doc.text"))
                ) {
                    Label("Export ratings", systemImage: "square.and.arrow.up")
                }
                .disabled(ratings.isEmpty)
            }
        }
        .task {
            ratings = await model.summaryRatings()
            await loadRecentEmails()
        }
    }

    // MARK: - Running tally

    private var tallySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Running tally").font(.headline)
                Spacer()
                Text("\(ratings.count) recorded")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(alignment: .top, spacing: 12) {
                TallyCard(tally: tally.onDevice)
                TallyCard(tally: tally.privateCloudCompute)
            }
        }
    }

    // MARK: - Recent emails

    private var recentEmailsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Recent emails").font(.headline)
                Spacer()
                if isLoadingEmails {
                    ProgressView().controlSize(.small)
                }
            }
            if !model.isGmailConnected {
                ContentUnavailableView(
                    "Gmail not connected",
                    systemImage: "envelope.badge.shield.half.filled",
                    description: Text("Connect Gmail in Settings to pick recent emails for comparison.")
                )
            } else if let emailLoadError {
                Text(emailLoadError)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if emails.isEmpty && !isLoadingEmails {
                Text("No recent emails found.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(emails) { item in
                        Button {
                            Task { await selectEmail(item) }
                        } label: {
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.subject.isEmpty ? "(No subject)" : item.subject)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    Text("\(item.sender) · \(item.date)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    if !item.snippet.isEmpty {
                                        Text(item.snippet)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer()
                                if selectedSummary?.id == item.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.tint)
                                }
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                selectedSummary?.id == item.id
                                    ? Color.accentColor.opacity(0.12)
                                    : Color.secondary.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 8)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - Side-by-side comparison

    private var comparisonSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let email = selectedEmail {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(email.subject.isEmpty ? "(No subject)" : email.subject)
                            .font(.headline)
                        Text("\(email.sender) · \(email.date)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Re-run") {
                        Task { await runComparison(for: email) }
                    }
                    .disabled(!runningTargets.isEmpty)
                }

                HStack(alignment: .top, spacing: 12) {
                    summaryColumn(for: .onDevice, email: email)
                    summaryColumn(for: .privateCloudCompute, email: email)
                }
            } else if isLoadingMessage {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading email…").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func summaryColumn(for target: SummaryTarget, email: GmailMessage) -> some View {
        let result = results[target]
        let isRunning = runningTargets.contains(target)
        let selectedRating = Binding<SummaryRatingValue?>(
            get: { draftRating[target] },
            set: { draftRating[target] = $0 }
        )
        let noteBinding = Binding<String>(
            get: { draftNote[target] ?? "" },
            set: { draftNote[target] = $0 }
        )

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(target.displayName).font(.subheadline.bold())
                Spacer()
                if let result {
                    Text(Self.formatDuration(Double(result.durationMs)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if isRunning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Summarising…").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 80, alignment: .center)
            } else if let result {
                switch result.status {
                case .summarised(let text):
                    Text(text)
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            ForEach(SummaryRatingValue.allCases, id: \.self) { value in
                                Button(value.displayName) {
                                    selectedRating.wrappedValue = value
                                }
                                .buttonStyle(.bordered)
                                .tint(selectedRating.wrappedValue == value ? .accentColor : .secondary)
                                .controlSize(.small)
                            }
                        }

                        TextField("Optional note (never includes email content)", text: noteBinding)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)

                        HStack {
                            Button("Save rating") {
                                guard let rating = selectedRating.wrappedValue else { return }
                                Task { await recordRating(email: email, result: result, rating: rating) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(selectedRating.wrappedValue == nil)

                            if savedTargets.contains(target) {
                                Label("Saved", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }
                        }
                    }

                case .tooLongForContext:
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Too long for on-device context", systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline.bold())
                            .foregroundStyle(.orange)
                        Text(
                            "Estimated ~\(result.estimatedInputTokens) tokens (limit \(EmailSummaryLimits.onDeviceContextWindow)). Not truncated."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        HStack {
                            Button("Log too long") {
                                Task { await recordRating(email: email, result: result, rating: nil) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            if savedTargets.contains(target) {
                                Label("Logged", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))

                case .failed(let message):
                    Label(message, systemImage: "xmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } else {
                Text("Waiting…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Actions

    private func loadRecentEmails() async {
        guard model.isGmailConnected else {
            emails = []
            emailLoadError = nil
            return
        }
        isLoadingEmails = true
        emailLoadError = nil
        defer { isLoadingEmails = false }
        do {
            emails = try await model.gmailClient.listRecentMessages(maxResults: 30)
        } catch {
            emailLoadError = error.localizedDescription
        }
    }

    private func selectEmail(_ summary: GmailMessageSummary) async {
        selectedSummary = summary
        selectedEmail = nil
        results = [:]
        draftRating = [:]
        draftNote = [:]
        savedTargets = []
        isLoadingMessage = true
        defer { isLoadingMessage = false }

        do {
            let full = try await model.gmailClient.readMessage(id: summary.id)
            selectedEmail = full
            await runComparison(for: full)
        } catch {
            model.lastError = error.localizedDescription
        }
    }

    private func runComparison(for email: GmailMessage) async {
        results = [:]
        savedTargets = []
        runningTargets = Set(SummaryTarget.allCases)

        for target in SummaryTarget.allCases {
            let result = await model.summariseEmail(email, on: target)
            if let result {
                results[target] = result
            }
            runningTargets.remove(target)
        }
    }

    private func recordRating(email: GmailMessage, result: EmailSummaryResult, rating: SummaryRatingValue?) async {
        let record = SummaryRatingRecord(
            emailID: email.id,
            target: result.target,
            model: result.model,
            outcome: result.status.outcomeKind,
            rating: rating,
            note: draftNote[result.target],
            durationMs: result.durationMs
        )
        await model.saveSummaryRating(record)
        ratings = await model.summaryRatings()
        savedTargets.insert(result.target)
    }

    static func formatDuration(_ ms: Double) -> String {
        if ms >= 1_000 {
            return String(format: "%.2f s", ms / 1_000.0)
        }
        return "\(Int(ms.rounded())) ms"
    }
}

private struct TallyCard: View {
    let tally: ModelSummaryTally

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tally.target.displayName)
                .font(.subheadline.bold())
            HStack(spacing: 12) {
                stat("Good", tally.goodCount, color: .green)
                stat("Missing", tally.missingDetailCount, color: .orange)
                stat("Wrong", tally.wrongCount, color: .red)
                stat("Too long", tally.tooLongCount, color: .secondary)
            }
            HStack {
                Text("Rated: \(tally.totalRated)")
                Spacer()
                if let median = tally.medianDurationMs {
                    Text("Median: \(SummaryCompareView.formatDuration(median))")
                        .monospacedDigit()
                } else {
                    Text("Median: —")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }

    private func stat(_ label: String, _ count: Int, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("\(count)").font(.headline.monospacedDigit()).foregroundStyle(color)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

/// Transferable JSON payload for sharing summary ratings & timings without email content.
struct SummaryRatingsExportFile: Transferable {
    let records: [SummaryRatingRecord]

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { file in
            try SummaryRatingExporter.exportJSON(records: file.records)
        }
        .suggestedFileName("zwei-summary-ratings.json")
    }
}
