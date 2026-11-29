import Foundation
import Testing
import ZweiDomain

@Suite struct SummaryRatingTests {
    @Test func aFileStoreKeepsRatingsAcrossInstancesWithoutEmailContent() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("summary-ratings-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }

        let email = GmailMessage(
            id: "msg-secret-123",
            threadID: "thread-999",
            sender: "landlord@example.com",
            subject: "Lease renewal and rent increase",
            date: "Mon, 12 Oct 2026 09:00:00 +0000",
            body: "Dear tenant, your rent for Flat 4B will change next month."
        )
        let first = SummaryRatingRecord(
            emailID: email.id,
            target: .onDevice,
            outcome: .summarised,
            rating: .good,
            note: "Captured the key date",
            durationMs: 420,
            timestamp: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let second = SummaryRatingRecord(
            emailID: email.id,
            target: .privateCloudCompute,
            outcome: .summarised,
            rating: .missingDetail,
            note: nil,
            durationMs: 1_150,
            timestamp: Date(timeIntervalSince1970: 1_800_000_010)
        )

        let store = JSONLinesSummaryRatingStore(file: file)
        try await store.append(first)
        try await store.append(second)

        let loaded = try await JSONLinesSummaryRatingStore(file: file).records()
        #expect(loaded == [first, second])
        #expect(first.emailHash == second.emailHash)
        #expect(!first.emailHash.isEmpty)
        #expect(first.emailHash != email.id)

        let raw = try String(contentsOf: file, encoding: .utf8)
        for forbidden in [email.id, email.sender, email.subject, "Flat 4B", "rent"] {
            #expect(!raw.localizedCaseInsensitiveContains(forbidden))
        }
    }

    @Test func anEmptyFileStoreHasNoRecords() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("summary-ratings-empty-\(UUID().uuidString).jsonl")
        #expect(try await JSONLinesSummaryRatingStore(file: file).records().isEmpty)
    }

    @Test func tallyHandlesEmptyRecords() {
        let tally = SummaryTally.compute(from: [])
        for target in SummaryTarget.allCases {
            let modelTally = tally[target]
            #expect(modelTally.goodCount == 0)
            #expect(modelTally.missingDetailCount == 0)
            #expect(modelTally.wrongCount == 0)
            #expect(modelTally.tooLongCount == 0)
            #expect(modelTally.totalRated == 0)
            #expect(modelTally.medianDurationMs == nil)
        }
    }

    @Test func tallyComputesCountsAndOddAndEvenMediansPerModel() {
        let records = [
            // On-device: 3 summarised ratings (durations 900, 300, 500 -> median 500.0) + 1 tooLong (0ms, excluded from median)
            SummaryRatingRecord(emailID: "e1", target: .onDevice, outcome: .summarised, rating: .good, durationMs: 900),
            SummaryRatingRecord(emailID: "e2", target: .onDevice, outcome: .summarised, rating: .missingDetail, durationMs: 300),
            SummaryRatingRecord(emailID: "e3", target: .onDevice, outcome: .summarised, rating: .good, durationMs: 500),
            SummaryRatingRecord(emailID: "e4", target: .onDevice, outcome: .tooLongForContext, rating: nil, durationMs: 0),
            // PCC: 4 summarised ratings (durations 2000, 1000, 1500, 1201 -> sorted [1000, 1201, 1500, 2000] -> median 1350.5)
            SummaryRatingRecord(emailID: "e1", target: .privateCloudCompute, outcome: .summarised, rating: .good, durationMs: 2_000),
            SummaryRatingRecord(emailID: "e2", target: .privateCloudCompute, outcome: .summarised, rating: .good, durationMs: 1_000),
            SummaryRatingRecord(emailID: "e3", target: .privateCloudCompute, outcome: .summarised, rating: .wrong, durationMs: 1_500),
            SummaryRatingRecord(emailID: "e4", target: .privateCloudCompute, outcome: .summarised, rating: .missingDetail, durationMs: 1_201),
        ]

        let tally = SummaryTally.compute(from: records)

        let onDevice = tally[.onDevice]
        #expect(onDevice.goodCount == 2)
        #expect(onDevice.missingDetailCount == 1)
        #expect(onDevice.wrongCount == 0)
        #expect(onDevice.tooLongCount == 1)
        #expect(onDevice.totalRated == 3)
        #expect(onDevice.medianDurationMs == 500.0)

        let pcc = tally[.privateCloudCompute]
        #expect(pcc.goodCount == 2)
        #expect(pcc.missingDetailCount == 1)
        #expect(pcc.wrongCount == 1)
        #expect(pcc.tooLongCount == 0)
        #expect(pcc.totalRated == 4)
        #expect(pcc.medianDurationMs == 1_350.5)
    }

    @Test func exportContainsRatingsAndTimingsAndNoEmailContent() throws {
        let email = GmailMessage(
            id: "gmail-msg-42",
            threadID: "thread-42",
            sender: "doctor@clinic.example",
            subject: "Blood test results for October",
            date: "Tue, 13 Oct 2026 14:30:00 +0000",
            body: "Your cholesterol and vitamin D results are attached."
        )
        let summaryText = "The clinic sent your October blood test results."

        let records = [
            SummaryRatingRecord(
                emailID: email.id,
                target: .onDevice,
                outcome: .summarised,
                rating: .good,
                note: "Concise and accurate",
                durationMs: 380,
                timestamp: Date(timeIntervalSince1970: 1_800_000_000)
            ),
            SummaryRatingRecord(
                emailID: "gmail-msg-99",
                target: .onDevice,
                outcome: .tooLongForContext,
                rating: nil,
                note: nil,
                durationMs: 2,
                timestamp: Date(timeIntervalSince1970: 1_800_000_030)
            ),
            SummaryRatingRecord(
                emailID: email.id,
                target: .privateCloudCompute,
                outcome: .summarised,
                rating: .missingDetail,
                note: "Missed attachment mention",
                durationMs: 1_240,
                timestamp: Date(timeIntervalSince1970: 1_800_000_060)
            ),
        ]

        let data = try SummaryRatingExporter.exportJSON(
            records: records,
            exportedAt: Date(timeIntervalSince1970: 1_800_000_100)
        )
        let text = String(decoding: data, as: UTF8.self)

        // Strictly no email content or summary text in the export.
        for forbidden in [
            email.id, email.threadID, email.sender, email.subject, "cholesterol", "vitamin D", summaryText,
        ] {
            #expect(!text.localizedCaseInsensitiveContains(forbidden))
        }

        // Verify structure and exact keys of exported rating objects.
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(root.keys) == ["exportedAt", "tally", "ratings"])
        let exportedRatings = try #require(root["ratings"] as? [[String: Any]])
        #expect(exportedRatings.count == 3)

        let allowedKeys: Set<String> = [
            "id", "emailHash", "target", "model", "outcome", "rating", "note", "durationMs", "timestamp",
        ]
        for entry in exportedRatings {
            #expect(Set(entry.keys).isSubset(of: allowedKeys))
        }

        // Verify ratings, notes, outcome/tooLong, and timings survived round-trip.
        #expect(exportedRatings[0]["rating"] as? String == "good")
        #expect(exportedRatings[0]["note"] as? String == "Concise and accurate")
        #expect(exportedRatings[0]["durationMs"] as? Int == 380)
        #expect(exportedRatings[1]["outcome"] as? String == "tooLongForContext")
        #expect(exportedRatings[2]["target"] as? String == "privateCloudCompute")
        #expect(exportedRatings[2]["durationMs"] as? Int == 1_240)
    }
}
