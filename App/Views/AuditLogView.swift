import SwiftUI
import ZweiDomain

/// Every model call, newest first, filtered by tier and provider. Records hold no content.
struct AuditLogView: View {
    @Environment(AppModel.self) private var model
    @State private var records: [AuditRecord] = []
    @State private var filter = AuditFilter()

    var body: some View {
        List {
            Section {
                Picker("Tier", selection: $filter.tier) {
                    Text("All tiers").tag(Tier?.none)
                    ForEach(Tier.allCases, id: \.self) { tier in Text(tier.name).tag(Tier?.some(tier)) }
                }
                Picker("Provider", selection: $filter.provider) {
                    Text("All providers").tag(String?.none)
                    ForEach(AuditFilter.providers(in: records), id: \.self) { provider in
                        Text(provider).tag(String?.some(provider))
                    }
                }
            }
            Section {
                let shown = filter.apply(to: records)
                if shown.isEmpty {
                    Text("No model calls yet.").foregroundStyle(.secondary)
                }
                ForEach(shown) { record in AuditRow(record: record) }
            }
        }
        .navigationTitle("Audit log")
        .task { records = await model.auditRecords() }
        .refreshable { records = await model.auditRecords() }
    }
}

private struct AuditRow: View {
    let record: AuditRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(record.model.displayName).lineLimit(1)
                Spacer()
                Text(record.tier.name).font(.caption.bold())
            }
            HStack(spacing: 8) {
                Text(record.time, format: .dateTime.day().month().hour().minute().second())
                Text(record.kind.rawValue)
                Text("\(record.tokensIn) in · \(record.tokensOut) out")
                if record.zeroRetention { Text("zero retention") }
                if !record.succeeded { Text("failed").foregroundStyle(.red) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}
