import Testing
import ZweiDomain

/// The Private model reasons before answering on the Mac, and answers straight away on the iPhone (#97).
@Suite struct PrivateModelThinkingTests {
    @Test func theMacModelThinksAndTheIPhoneModelDoesNot() {
        #expect(Brain.privateModelThinks(macOS: true))
        #expect(!Brain.privateModelThinks(macOS: false))
        #if os(macOS)
            #expect(Brain.privateModelThinks)
        #else
            #expect(!Brain.privateModelThinks)
        #endif
    }
}
