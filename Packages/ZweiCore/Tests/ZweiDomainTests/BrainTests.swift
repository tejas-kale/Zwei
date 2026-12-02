import Foundation
import Testing
import ZweiDomain

@Suite struct BrainTests {
    @Test func stepUpChainFollowsSpec() {
        #expect(Brain.lite.stepUpChain == [.lite, .hydrogen, .neon])
        #expect(Brain.hydrogen.stepUpChain == [.hydrogen, .neon])
        #expect(Brain.neon.stepUpChain == [.neon, .hydrogen])
    }

    @Test func brainInitialisesFromModelID() {
        #expect(Brain(modelID: "gemini-3.5-flash-lite") == .lite)
        #expect(Brain(modelID: "gemini-4-hydrogen") == .hydrogen)
        #expect(Brain(modelID: "gemini-4-neon") == .neon)
        #expect(Brain(modelID: "unknown-model") == nil)
    }

    @Test func turnMetadataOriginLabelsMatchSpec() {
        #expect(TurnMetadata.Origin.routed.label == nil)
        #expect(TurnMetadata.Origin.forced.label == "forced")
        #expect(TurnMetadata.Origin.steppedUp(from: .lite).label == "↑ from Lite")
        #expect(TurnMetadata.Origin.steppedUp(from: .hydrogen).label == "↑ from Hydrogen")
        #expect(TurnMetadata.Origin.steppedUp(from: .neon).label == "↑ from Neon")
    }

    @Test func sourceEntryRoundTripsTurnMetadataAndDecodesLegacyJSONWithoutIt() throws {
        let metadata = TurnMetadata(
            origin: .steppedUp(from: .lite),
            durationMs: 1420,
            inputTokens: 1200,
            outputTokens: 310,
            cachedTokens: 800)
        let entry = SourceEntry(
            kind: .reply, writtenAt: Date(timeIntervalSince1970: 1_700_000_000), device: DeviceID("mac"),
            text: "Answer", status: .complete, author: Brain.hydrogen.model, turn: metadata)

        let data = try JSONEncoder().encode(entry)
        let decoded = try JSONDecoder().decode(SourceEntry.self, from: data)
        #expect(decoded.turn == metadata)

        // Existing stored entries without a `turn` key still decode cleanly.
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "turn")
        let legacyData = try JSONSerialization.data(withJSONObject: object)
        let legacyDecoded = try JSONDecoder().decode(SourceEntry.self, from: legacyData)
        #expect(legacyDecoded.turn == nil)
    }
}
