import Foundation
import Testing
import ZweiDomain

@Suite struct AlertPolicyTests {
    @Test func forgettingAPostClearsItsDeliveredAlertWithoutClearingUnknownPosts() {
        let post = SourceEntry(kind: .post, writtenAt: Date(), device: DeviceID("phone"), text: "Private brief")
        #expect(AlertPolicy.postsWhoseAlertsShouldClear(entries: [post]).isEmpty)
        #expect(AlertPolicy.postsWhoseAlertsShouldClear(entries: [post.redacted(at: Date())]) == [post.id])
        #expect(AlertPolicy.postsWhoseAlertsShouldClear(entries: []).isEmpty)
    }

    @Test func theWritingDeviceOnlyEnablesPhonePushWhenNeeded() {
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(!AlertPolicy.phonePushEnabled(writingDevice: .mac, macLastUsed: now.addingTimeInterval(-119), now: now))
        #expect(AlertPolicy.phonePushEnabled(writingDevice: .mac, macLastUsed: now.addingTimeInterval(-121), now: now))
        #expect(AlertPolicy.phonePushEnabled(writingDevice: .mac, macLastUsed: nil, now: now))
        #expect(!AlertPolicy.phonePushEnabled(writingDevice: .phone, macLastUsed: nil, now: now))
    }

    @Test func alertTextIdentifiesTheWorkflowAndOutcome() {
        #expect(AlertPolicy.title(workflowName: "Morning brief", isFailure: false, hasProposal: false) == "Morning brief posted")
        #expect(AlertPolicy.title(workflowName: "Morning brief", isFailure: false, hasProposal: true) == "Morning brief: Proposal waiting")
        #expect(AlertPolicy.title(workflowName: "Morning brief", isFailure: true, hasProposal: false) == "Morning brief: Run failed")
        #expect(AlertPolicy.title(workflowName: nil, isFailure: false, hasProposal: false) == "Zwei")
    }

    @Test func badgeCountsUnacknowledgedPostsAndOpenProposals() {
        let post = SourceEntry(kind: .post, writtenAt: Date(), device: DeviceID("mac"), text: "Brief")
        let proposal = SourceEntry(kind: .proposal, writtenAt: Date(), device: DeviceID("mac"), text: "Send mail")
        let acknowledgement = SourceEntry(kind: .reaction, writtenAt: Date(), device: DeviceID("phone"), target: post.id, text: "👍")
        #expect(AlertPolicy.needsYouCount(entries: [post, proposal]) == 2)
        #expect(AlertPolicy.needsYouCount(entries: [post, proposal, acknowledgement]) == 1)
    }

    @Test func phoneDefersToARecentlyUsedMac() {
        let now = Date(timeIntervalSince1970: 1000)
        #expect(!AlertPolicy.phoneLocalAlert(macLastUsed: now.addingTimeInterval(-120), now: now))
        #expect(AlertPolicy.phoneLocalAlert(macLastUsed: now.addingTimeInterval(-121), now: now))
        #expect(AlertPolicy.phoneLocalAlert(macLastUsed: nil, now: now))
        #expect(AlertPolicy.phoneLocalAlert(macLastUsed: now.addingTimeInterval(1), now: now))
    }

    @Test func aTurnAndTheForegroundNeverShowABanner() {
        #expect(!AlertPolicy.shouldShowBanner(isPost: false, isForeground: false))
        #expect(!AlertPolicy.shouldShowBanner(isPost: true, isForeground: true))
        #expect(AlertPolicy.shouldShowBanner(isPost: true, isForeground: false))
    }

    /// The Mac app can be the active app with no Chat on screen (only Settings, or just after closing the window);
    /// a Post must still alert then.
    @Test func theMacChatIsInFrontOnlyWhenItsWindowIsMain() {
        #expect(AlertPolicy.isChatInFront(appIsActive: true, chatWindowIsMain: true))
        #expect(!AlertPolicy.isChatInFront(appIsActive: true, chatWindowIsMain: false))
        #expect(!AlertPolicy.isChatInFront(appIsActive: false, chatWindowIsMain: true))
        #expect(AlertPolicy.shouldShowBanner(
            isPost: true, isForeground: AlertPolicy.isChatInFront(appIsActive: true, chatWindowIsMain: false)))
    }

    /// The Mac gets no CloudKit pushes, so while it is in use it fetches. Otherwise the iPhone defers its Alert to the
    /// Mac, the Mac never sees the Post, and neither alerts.
    @Test func aMacInUseFetchesExactlyWhenTheIPhoneDefersToIt() {
        let now = Date(timeIntervalSince1970: 1000)
        let times: [Date?] = [now, now.addingTimeInterval(-60), now.addingTimeInterval(-120),
                              now.addingTimeInterval(-121), now.addingTimeInterval(5), nil]
        for lastUsed in times {
            #expect(AlertPolicy.macShouldFetchChanges(macLastUsed: lastUsed, now: now)
                == !AlertPolicy.phoneLocalAlert(macLastUsed: lastUsed, now: now))
        }
        #expect(AlertPolicy.macShouldFetchChanges(macLastUsed: now.addingTimeInterval(-30), now: now))
    }
}
