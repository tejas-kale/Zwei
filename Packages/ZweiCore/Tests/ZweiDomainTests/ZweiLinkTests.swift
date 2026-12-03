import Foundation
import Testing
import ZweiDomain

/// `zwei://` links: a Source entry's link round-trips, and other routes (X's OAuth callback) are not Chat links.
@Suite struct ZweiLinkTests {
    @Test func aSourceEntryLinkRoundTrips() throws {
        let id = EntryID()
        let url = ZweiLink.entry(id).url
        #expect(url.absoluteString == "zwei://entry/\(id.rawValue.uuidString)")
        #expect(ZweiLink(url: url) == .entry(id))
    }

    @Test func aSourceEntryLinkIsReadWhateverTheCaseOfItsSchemeHostAndID() throws {
        let id = EntryID()
        let url = try #require(URL(string: "ZWEI://Entry/\(id.rawValue.uuidString.lowercased())"))
        #expect(ZweiLink(url: url) == .entry(id))
    }

    @Test func otherLinksAreNotChatLinks() throws {
        for text in [
            "zwei://oauth/x?code=abc&state=xyz",
            "zwei://entry/",
            "zwei://entry/not-an-id",
            "zwei://entry/\(UUID().uuidString)/extra",
            "https://entry/\(UUID().uuidString)",
        ] {
            let url = try #require(URL(string: text))
            #expect(ZweiLink(url: url) == nil, "\(text)")
        }
    }
}
