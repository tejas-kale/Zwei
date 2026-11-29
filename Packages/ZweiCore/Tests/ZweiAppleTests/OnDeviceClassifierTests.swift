#if canImport(FoundationModels)
    import Foundation
    import FoundationModels
    import Testing
    import ZweiApple
    import ZweiDomain

    /// The real classifier on Apple's on-device model. Skipped where the model is unavailable.
    @Suite(.enabled(if: OnDeviceClassifier().isAvailable, "Needs Apple's on-device model"))
    struct OnDeviceClassifierTests {
        @Test func itReturnsATypedLabelWellUnderASecond() async throws {
            let classifier = OnDeviceClassifier()
            classifier.prewarm()
            // The first call loads the model; time the warm ones, as typing would see them.
            _ = try await classifier.classify("Hello")

            for text in ["What shall I cook tonight?", "My blood test results came back high"] {
                let started = ContinuousClock.now
                let result = try await classifier.classify(text)
                let took = ContinuousClock.now - started
                #expect(took < .milliseconds(900), "\(text) took \(took)")
                #expect((0...1).contains(result.confidence))
            }
        }
    }
#endif
