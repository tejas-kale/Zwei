import Foundation
import Testing
import ZweiDomain

@Suite struct AlertPolicyTests {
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

    @Test func aTurnAndTheForegroundNeverShowABanner() {
        #expect(!AlertPolicy.shouldShowBanner(isPost: false, isForeground: false))
        #expect(!AlertPolicy.shouldShowBanner(isPost: true, isForeground: true))
        #expect(AlertPolicy.shouldShowBanner(isPost: true, isForeground: false))
    }
}
