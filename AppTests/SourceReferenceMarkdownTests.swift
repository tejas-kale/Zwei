import Foundation
import Testing
import ZweiDomain
import ZweiSource

@MainActor @Suite struct SourceReferenceMarkdownTests {
    @Test func anAssistantReplyPreviewRendersEmphasisAndListMarkers() throws {
        let source = try SourceStore.open(at: nil, device: DeviceID("test"))
        let entry = try source.append(NewEntry(kind: .reply, text: "Draft **Morning brief**\n\n- **Schedule:** Daily"))
        let preview = MarkdownFormatting.sourcePreview(entry)

        #expect(String(preview.characters) == "Draft Morning brief\n\n• Schedule: Daily")
        #expect(preview.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
    }
}
