import Testing
import ZweiDomain

/// Each device's Private model and rules (#97, #98, #101): the Mac's larger model reasons before answering and keeps
/// a 32K working context; the iPhone's answers straight away with 8K, downloads only on Wi-Fi and unloads in the
/// background.
@Suite struct PrivateModelProfileTests {
    @Test func theMacModelThinksAndTheIPhoneModelDoesNot() {
        #expect(PrivateModelProfile.mac.thinks)
        #expect(!PrivateModelProfile.iPhone.thinks)
    }

    @Test func theIPhonesWorkingContextIs8KAndTheMacs32K() {
        #expect(PrivateModelProfile.iPhone.contextMaxTokens == 8_000)
        #expect(PrivateModelProfile.iPhone.contextKeepRecentTokens == 2_000)
        #expect(PrivateModelProfile.mac.contextMaxTokens == 32_000)
        #expect(PrivateModelProfile.mac.contextKeepRecentTokens == 8_000)
    }

    @Test func onlyTheIPhoneDownloadsOnWiFiAndUnloadsInTheBackground() {
        #expect(PrivateModelProfile.iPhone.downloadsOnlyOnWiFi)
        #expect(PrivateModelProfile.iPhone.unloadsInBackground)
        #expect(!PrivateModelProfile.mac.downloadsOnlyOnWiFi)
        #expect(!PrivateModelProfile.mac.unloadsInBackground)
    }

    @Test func thisDeviceIsTheMacOrTheIPhone() {
        #if os(macOS)
            #expect(PrivateModelProfile.thisDevice == .mac)
        #else
            #expect(PrivateModelProfile.thisDevice == .iPhone)
        #endif
        #expect(Brain.private.modelID == PrivateModelProfile.thisDevice.modelID)
    }

    @Test func eitherDevicesModelIsThePrivateBrain() {
        #expect(Brain(modelID: PrivateModelProfile.mac.modelID) == .private)
        #expect(Brain(modelID: PrivateModelProfile.iPhone.modelID) == .private)
    }
}
