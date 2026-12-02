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

    @Test func aTurnAndTheForegroundNeverShowABanner() {
        #expect(!AlertPolicy.shouldShowBanner(isPost: false, isForeground: false))
        #expect(!AlertPolicy.shouldShowBanner(isPost: true, isForeground: true))
        #expect(AlertPolicy.shouldShowBanner(isPost: true, isForeground: false))
    }
}
