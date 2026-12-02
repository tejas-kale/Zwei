import Foundation
import Testing
import ZweiDomain

/// Redaction leaves a dated "Forgotten on …" marker in the Chat; the redacted entries themselves are not shown.
@Suite struct ForgottenTimelineTests {
    let device = DeviceID("iphone")
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func theChatShowsTheMarkerInPlaceOfForgottenEntries() {
        let secret = SourceEntry(kind: .message, writtenAt: start, device: device, text: "secret")
        let reply = SourceEntry(
            kind: .reply, writtenAt: start + 1, device: device, target: secret.id, text: "ok", status: .complete)
        let kept = SourceEntry(kind: .message, writtenAt: start + 2, device: device, text: "Bike is blue")
        let marker = SourceEntry(
            kind: .forgotten, writtenAt: start + 60, device: device, text: "Forgotten",
            forget: ForgetPayload(entryIDs: [secret.id, reply.id]))

        let timeline = ChatTimeline([
            secret.redacted(at: marker.writtenAt), reply.redacted(at: marker.writtenAt), kept, marker,
        ])

        #expect(timeline.entries.map(\.id) == [kept.id, marker.id])
        #expect(timeline.newestReplyID == nil)
    }
}
