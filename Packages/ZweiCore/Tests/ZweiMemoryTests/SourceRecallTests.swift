import Foundation
import Synchronization
import Testing
import ZweiDomain
import ZweiMemory
import ZweiSource

@Suite struct SourceRecallTests {
    let device = DeviceID("test-mac")

    func makeStore(start: Date = Date(timeIntervalSince1970: 1_800_000_000)) throws -> SourceStore {
        let tick = Mutex(start)
        return try SourceStore.open(at: nil, device: device) {
            tick.withLock { current in
                current = current.addingTimeInterval(1)
                return current
            }
        }
    }

    @Test func ftsSearchRanksByBM25AndReturnsEntryIDsAndSnippets() throws {
        let source = try makeStore()
        // Long entry mentioning "boiler" only once: lower BM25 score.
        let filler = Array(repeating: "general household notes about gardening and painting", count: 8)
            .joined(separator: " ")
        let weak = try source.append(.message("\(filler) The boiler was checked briefly. \(filler)"))
        // Short, dense entry mentioning "boiler" repeatedly: higher BM25 score.
        let strong = try source.append(
            .message("Boiler inspection: the boiler pressure dropped and the boiler pilot light went out."))
        _ = try source.append(.message("Booked the dentist for Thursday afternoon."))

        let hits = try SourceRecall.search("boiler", in: source, limit: 10)

        #expect(hits.map(\.entry.id) == [strong.id, weak.id])
        #expect(hits[0].snippet.localizedCaseInsensitiveContains("boiler"))
        #expect(hits[1].snippet.localizedCaseInsensitiveContains("boiler"))
        // Long text is windowed around the match rather than dumped verbatim.
        #expect(hits[1].snippet.count < weak.text.count)
        #expect(hits[1].snippet.contains("…"))
    }

    @Test func ftsSearchFallsBackCleanlyOnPunctuatedQueries() throws {
        let source = try makeStore()
        let entry = try source.append(.message("The boiler in the basement started rattling last month."))

        let hits = try SourceRecall.search("what's the boiler?", in: source, limit: 10)

        // Punctuated query should not throw an FTS5 syntax error; matching words still work when present.
        let boilerHits = try SourceRecall.search("boiler?", in: source, limit: 10)
        #expect(boilerHits.map(\.entry.id) == [entry.id])
        #expect(hits.isEmpty || hits.allSatisfy { !$0.snippet.isEmpty })
    }

    @Test func regexSearchMatchesPatternsAndReturnsEntryIDsAndSnippets() throws {
        let source = try makeStore()
        let first = try source.append(.message("Invoice #4021 for boiler repair came to £240."))
        _ = try source.append(.message("Picked up groceries on the way home."))
        let second = try source.append(.message("Follow-up invoice #4099 for radiator bleed was £85."))

        let hits = try SourceRecall.regexSearch(#"invoice\s+#\d{4}"#, in: source, limit: 10)

        // Newest match first.
        #expect(hits.map(\.entry.id) == [second.id, first.id])
        #expect(hits[0].snippet.contains("#4099"))
        #expect(hits[1].snippet.contains("#4021"))
    }

    @Test func regexSearchSupportsCaseSensitiveFlagAndRejectsInvalidPatterns() throws {
        let source = try makeStore()
        let upper = try source.append(.message("BOILER error code E119"))
        _ = try source.append(.message("boiler routine service"))

        let caseSensitive = try SourceRecall.regexSearch(#"(?-i)BOILER"#, in: source, limit: 10)
        #expect(caseSensitive.map(\.entry.id) == [upper.id])

        #expect(throws: RecallError.self) {
            _ = try SourceRecall.regexSearch("[unclosed", in: source, limit: 10)
        }
    }
}
