# Apple APIs on OS 27 — FoundationModels, Private Cloud Compute, CloudKit encryption

SDK: Xcode 27.2 (27B52), macOS SDK 27.2, iOS SDK 27.2. Interface files read:

- FM (macOS): `/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/System/Library/Frameworks/FoundationModels.framework/Versions/A/Modules/FoundationModels.swiftmodule/arm64e-apple-macos.swiftinterface`
  (`FM:` + line number below; the module is version 2.1.14; iOS has the same API in
  `iPhoneOS.sdk/System/Library/Frameworks/FoundationModels.framework/Modules/FoundationModels.swiftmodule/arm64e-apple-ios.swiftinterface`)
- FM docs: the same path with `.swiftdoc` (read with `strings`)
- CloudKit: `.../MacOSX.sdk/System/Library/Frameworks/CloudKit.framework/Headers/CKRecord.h` and
  `.../CloudKit.framework/Versions/A/Modules/CloudKit.swiftmodule/arm64e-apple-macos.swiftinterface` (`CK:`)

## FoundationModels: models and availability

- `final class SystemLanguageModel` (FM:261): `static var default`; `init(useCase: .general | .contentTagging, guardrails: .default | .permissiveContentTransformations)`;
  `init(adapter:guardrails:)`; `availability: Availability` (`.available` / `.unavailable(.deviceNotEligible | .appleIntelligenceNotEnabled | .modelNotReady)`);
  `isAvailable: Bool`; `supportedLanguages`, `supportsLocale(_:)`.
- Context size: `SystemLanguageModel.contextSize: Int` (FM:446). It is back-deployed and returns 4096 before OS 27; on
  OS 27 it reads `_contextSize` (8,192 per the design note; not measured here, and it can read 0 just after launch
  according to kit comments).
- Token counting (OS 27): `tokenCount(for prompt: some PromptRepresentable) async throws -> Int` (FM:411), also
  for `Instructions`, `[any Tool]`, `GenerationSchema`, and `some Collection<Transcript.Entry>` (FM:411–435). Use it to
  route "over 8K → Mac" before sending.
- `final class PrivateCloudComputeLanguageModel` (FM:46): `convenience init()`; `availability` (`.available` /
  `.unavailable(.deviceNotEligible | .systemNotReady)`); `isAvailable`; `quotaUsage: QuotaUsage` (`status: .belowLimit(isApproachingLimit:) | .limitReached`,
  `resetDate`, `isLimitReached`, `limitIncreaseSuggestion?.show()`) (FM:212–232); `contextSize: Int { get async throws }` (FM:136);
  `supportedLanguages`, `supportsLocale`. It is `Observable`.
- Both conform to `protocol LanguageModel: Sendable` (FM:1490): `associatedtype Executor: LanguageModelExecutor`,
  `capabilities: LanguageModelCapabilities` (`.vision`, `.guidedGeneration`, `.reasoning`, `.toolCalling`),
  `executorConfiguration`. **Apps can implement their own model**: `protocol LanguageModelExecutor` (FM:1754),
  `init(configuration:)`, `prewarm(model:transcript:)`,
  `respond(to: LanguageModelExecutorGenerationRequest, model:, streamingInto: LanguageModelExecutorGenerationChannel) async throws`.
  You stream events with `channel.send(.response(action: .appendText(text, tokenCount:)))` (FM:1925),
  `.toolCalls(...)` and `.reasoning(...)`. The request carries `transcript`, `enabledToolDefinitions`, `schema`,
  `generationOptions`, `contextOptions` (FM:1962). This is how a fake on-device or PCC model could be built for tests
  (untried).

## Entitlement for PCC

- The SDK does not name the entitlement key. The PCC class docs (swiftdoc) say only: "To develop with PCC you must meet
  certain eligibility requirements … request access to the managed entitlement, see
  https://developer.apple.com/private-cloud-compute/".
- I found no PCC key in `DVTPortalCachedPortalCapabilities.json` (only `com.apple.developer.foundation-model-adapter`
  is there, which is for adapters, not PCC). **Key string unverified.** Get it from the Apple portal once it is granted;
  it will show up in the provisioning profile.
- Design note 0002: it needs the Small Business Program, works in development, TestFlight and ad hoc builds, has a daily
  per-user quota, and a 32K context.

## Sessions

- `final class LanguageModelSession` (FM:1983), `Observable`. Its inits:
  - `init(model: some LanguageModel, tools: [any Tool] = [], instructions: String? | Instructions? = nil)` (FM:2025–2028)
  - `init(model:tools:transcript:)` (FM:2022)
  - The SystemLanguageModel-default variants (FM:39–42).
- Properties: `transcript`, `isResponding`, `usage: LanguageModelSession.Usage` (FM:2057, OS 27; `input.totalTokenCount`,
  `input.cachedTokenCount`, `output.totalTokenCount`, `output.reasoningTokenCount`, as the kit uses them),
  `transcriptErrorHandlingPolicy`, `prewarm(promptPrefix:)` (FM:2033).
- `respond(to: String | Prompt, options: GenerationOptions = .init()) async throws -> Response<String>` (FM:2163–2167).
- Guided: `respond<Content: Generable>(to: String, generating: Content.Type, includeSchemaInPrompt: Bool = true, options:) -> Response<Content>` (FM:2191).
  The OS 27 overloads add `contextOptions: ContextOptions(includeSchemaInPrompt:reasoningLevel:)` and `metadata:` (FM:2243).
- Streaming: `streamResponse(to:options:) -> ResponseStream<String>`, plus `generating:` and `schema:` variants (FM:2125–2160).
- `Response<Content>` (FM:2040): `content`, `rawContent: GeneratedContent`, `transcriptEntries`, `usage`.
- `GenerationOptions(samplingMode:temperature:maximumResponseTokens:)`, plus `toolCallingMode` (FM:3373–3391).
  `ContextOptions.ReasoningLevel`: `.light`, `.moderate`, `.deep`, `.custom(String)` (FM:3305–3318; for reasoning models such as PCC).
- FM's own `protocol Tool` (FM:3227): `name`, `description`, `parameters: GenerationSchema`, `call(arguments:) async throws -> Output`.
  Not needed inside the kit, which bridges tools itself; you only need it for direct sessions.

## Guided generation (the classifier)

Macros (FM:1134–1149): `@Generable(description:)`, `@Guide(description:)`, `@Guide(description:, .anyOf([...]))`,
`@Guide(description:, .range(0...100))`, `@Guide(description:, Regex)`. `GenerationGuide` statics: `constant`,
`anyOf([String])`, `minimum/maximum/range` for Int, Float, Double and Decimal (FM:1420–1447).

```swift
@Generable struct PrivacyLabel {
  @Guide(description: "P1 personal, P2 sensitive", .anyOf(["P1", "P2"])) var tier: String
  @Guide(description: "Confidence 0-100", .range(0...100)) var confidence: Int
}
let session = LanguageModelSession(model: SystemLanguageModel(useCase: .contentTagging), instructions: "…")
let label = try await session.respond(to: text, generating: PrivacyLabel.self).content
```

Use a fresh session per message, so earlier messages don't build up context. Wrap the call in a timeout task; an
error, a timeout or low confidence counts as P2. The `contentTagging` use case may suit classification better than
`general`; this is untested.

## Errors

- `LanguageModelError` (OS 27, `@nonexhaustive`, FM:1555): `.contextSizeExceeded(ContextSizeExceeded{contextSize, tokenCount})`,
  `.rateLimited(RateLimited{resetDate})`, `.guardrailViolation`, `.refusal`, `.unsupportedCapability`,
  `.unsupportedTranscriptContent`, `.unsupportedGenerationGuide`, `.unsupportedLanguageOrLocale`, `.timeout`.
  Every payload has a public init, e.g. `ContextSizeExceeded(contextSize:tokenCount:debugDescription:metadata:)`
  (FM:1594), so fakes can throw them.
- `LanguageModelSession.GenerationError` (FM:3718, older API, still thrown): `.exceededContextWindowSize`,
  `.assetsUnavailable`, `.guardrailViolation`, `.unsupportedGuide`, `.unsupportedLanguageOrLocale`, `.decodingFailure`,
  `.rateLimited`, `.concurrentRequests`, `.refusal`.
- `PrivateCloudComputeLanguageModel.Error` (FM:156): `.networkFailure`, `.quotaLimitReached(QuotaLimitReached{resetDate, limitIncreaseSuggestion})`,
  `.serviceUnavailable`. All have public inits (FM:181–207).
- `SystemLanguageModel.Error.assetsUnavailable` (FM:617).
- `LanguageModelSession.ToolCallError(tool:underlyingError:)`.
- Undocumented cases seen by the kit (`FoundationModelsProvider.swift:523–548`): a PCC overflow can arrive as an
  `NSError` with domain `com.apple.GenerativeFunctionsFoundation.GenerativeError`, code 1020000. Codes 2xxxxxx mean the
  system cancelled the request, and 3xxxxxx mean a network failure. In the iOS Simulator, every failure on the Mac's
  side is `ModelManagerError` 1001.
- Zwei mapping: PCC quota → `.quotaLimitReached` or `quotaUsage.isLimitReached` (check **before** sending, to skip PCC);
  context over 32K → `contextSizeExceeded` or the 1020000 code, or pre-count; everything else → generic failure.

## CloudKit encrypted fields

- `CKRecord.encryptedValues: CKRecordKeyValueSetting` (`CKRecord.h:417–437`, macOS 12 / iOS 15+). Swift subscripts:
  `record.encryptedValues[key] as T?` for any `CKRecordValueProtocol` (String, Date, Data, numbers, arrays) (CK:934–942).
  ```swift
  record.encryptedValues["text"] = messageText          // E2E encrypted with the user's iCloud keys
  record["tier"] = "P2"; record["createdAt"] = Date()    // plain metadata
  let text: String? = record.encryptedValues["text"]
  ```
- Rules from the header: any CloudKit type can be encrypted except `CKAsset` (always encrypted) and `CKRecord.Reference`
  (never encrypted). You can only encrypt **new** fields: an existing plain field cannot become encrypted. Not in the
  public DB. **Encrypted fields cannot be indexed, queried or sorted.** So keep sort and query keys (timestamps, chat
  id, tier) plain.
- Sync: `CKSyncEngine` (macOS 14 / iOS 17; CK:1617) with `CKSyncEngineDelegate.handleEvent(_:syncEngine:)` and
  `nextRecordZoneChangeBatch(_:syncEngine:)` (CK:1657). It is the supported way to drive private-DB sync without
  SwiftData. Use a custom zone in the private database (needed for change tracking and atomic deletes).
- Testing seam: wrap record I/O behind a Zwei protocol. The fake store records which keys went through
  `encryptedValues` and which went through plain subscripts. Nothing of this can be tested against real CloudKit
  headless; it needs a signed app with the iCloud entitlement and container (`com.apple.developer.icloud-container-identifiers`,
  `com.apple.developer.icloud-services = CloudKit`).
