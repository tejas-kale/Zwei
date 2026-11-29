#if canImport(FoundationModels)
    import Foundation
    import FoundationModels
    import ZweiDomain

    /// Labels a message P1 or P2 with Apple's on-device model, using guided generation so the answer is always a
    /// typed label and a confidence. A fresh session per message, so earlier messages never build up context.
    ///
    /// The engine adds the timeout and the fail-closed rules; this type only asks the model.
    public struct OnDeviceClassifier: PrivacyClassifier {
        public let model = ModelID(provider: "apple", model: "on-device-classifier")

        private let languageModel: SystemLanguageModel

        public init(languageModel: SystemLanguageModel = SystemLanguageModel(useCase: .contentTagging)) {
            self.languageModel = languageModel
        }

        /// Whether the on-device model can answer here (Apple Intelligence on, model downloaded).
        public var isAvailable: Bool { languageModel.isAvailable }

        public func classify(_ text: String) async throws -> Classification {
            let session = LanguageModelSession(model: languageModel, instructions: Self.instructions)
            let answer = try await session.respond(
                to: text, generating: PrivacyLabel.self,
                options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 24)
            ).content
            return Classification(
                tier: answer.label == "P1" ? .p1 : .p2, confidence: Double(min(max(answer.confidence, 0), 100)) / 100)
        }

        /// Starts loading the model, so the first label while typing comes quickly.
        public func prewarm() {
            LanguageModelSession(model: languageModel, instructions: Self.instructions).prewarm()
        }

        static let instructions = """
            You label how private a chat message is. Answer P2 (sensitive) if the message reveals or asks about \
            health, money, legal matters, relationships, work secrets, identity documents, passwords, precise \
            locations, or private details about another person. Otherwise answer P1 (personal). Give your \
            confidence from 0 to 100. Do not answer the message itself.
            """
    }

    @Generable
    struct PrivacyLabel {
        @Guide(description: "P1 for personal, P2 for sensitive", .anyOf(["P1", "P2"]))
        var label: String
        @Guide(description: "How sure you are, from 0 to 100", .range(0...100))
        var confidence: Int
    }
#endif
