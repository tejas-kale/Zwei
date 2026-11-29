# PiDurableKit fork — notes for Zwei implementers

Source: https://github.com/tejas-kale/PiDurableKit @ `4e1120bbdc7c5329a2f3c05a22bec4b9c9a076bb`
("Let Keychain credentials sync through iCloud Keychain"). Clone: `/tmp/claude-501/zwei-notes/src/kit`.
Paths below are relative to `Sources/PiDurableKit/` unless stated.

## Package

- `Package.swift`: swift-tools 6.0; one product `.library(name: "PiDurableKit")`; platforms iOS 17, macOS 14,
  visionOS 1, tvOS 17; links `sqlite3`; resources `pi-durable.js` (3.2 MB JS bundle run in JavaScriptCore),
  `quickjs.wasm`, docs. No external package deps.
- Dependency line for Zwei:
  `.package(url: "https://github.com/tejas-kale/PiDurableKit", revision: "4e1120bbdc7c5329a2f3c05a22bec4b9c9a076bb")`
  product: `.product(name: "PiDurableKit", package: "PiDurableKit")`.
- Apple providers are compiled only under `#if canImport(FoundationModels)` and are `@available(iOS 27, macOS 27)`
  (`FoundationModelsProvider.swift:1,22`).
- The architecture: Swift ⇄ JSON bridge ⇄ pi-durable/pi-ai in JS. All provider HTTP goes through `URLSession`
  (`Runtime/Network.swift`).

## Opening a harness (the store)

```swift
let models = Models(credentials: .keychain(service: "Zwei.models", synchronizable: true), builtinProviders: false, catalog: nil)
let harness = try await Harness.open(.sqlite(at: url), models: models, extensions: [zweiTools], settings: settings)
let conv = try await harness.createConversation(agent: AgentChange(model: .applePrivateCloudCompute))
```

- `Models.init(credentials:builtinProviders:catalog:runtime:)` — `Models.swift:34`. For tests use
  `Models(builtinProviders: false, runtime:)`; `catalog: nil` avoids pi.dev network catalog fetches.
- `Harness.open(_ storage:models:extensions:settings:environment:resume:onConversationCreated:clock:timer:onWake:onReport:identity:telemetry:)`
  — `Harness.swift:240`. `harness.close()` — `Harness.swift:621`.
- Storage (`Harness.swift:5–60`): `.memory` (default; use in tests), `.sqlite(at: URL, tablePrefix:)` (`:28`),
  `.sqlite(database: some SQLiteDatabase, tablePrefix:)` (`:48`), `.jsonl(at:)`.
  SQLite schema is migrated to v2 on open; no downgrade (README "Persistence").
- `harness.root(agent:initialize:)` `:313`; `createConversation(ownedBy:agent:initialize:)` `:350`;
  `conversation(_ id:)` `:337`; `submission(_:)` `:406`; `abortSubmission(_:in:)` `:414`; `watchEvents(_:)` `:396`.
- A storage error fails and closes the harness: later calls throw `PiDurableError.sessionFailed`; reopen recovers
  (`Errors.swift:11`).
- **Kit issue #5 (open):** nothing stops two harnesses opening the same file; both resume unfinished runs and tool calls
  run twice. Zwei rule: exactly one `Harness` per store per process, store file per device, never in CloudKit/iCloud
  Drive. Guard it yourself (e.g. a process-wide singleton, or your own `flock` on `<path>.lock`).

## Conversation API (`Conversation.swift`)

- `submit(_ text:, whenBusy: .followUp|.steer|.reject, requestId:, entry: InputEntry?) -> Submission` `:57`.
  `requestId` dedupes after a crash.
- `configure(AgentChange)` `:96` — change model per conversation; applies from the next model request.
  `AgentChange(model:thinkingLevel:extensions:tools:modelTools:instructions:cwd:reset:)` `Agent.swift:214`.
- `abort(background:)` `:105` — "stop": withdraws queued inputs, aborts the run, returns when idle. The settled
  submission is `.unanswered(reason: "aborted")` (kit test `FoundationModelsTests.swift:165–179`).
- `fork(at:ownedBy:)` `:136`, `reset(handoff:)` `:117`, `view()` `:161`, `views()` `:174` (latest-only stream for SwiftUI),
  `entries(...)` `:211`, `usage()` `:245`, `document/update/values` (typed per-conversation state) `:264–278`.
- `Submission.wait() -> SubmissionRecord` (`Submission.swift`); `SubmissionRecord.Status`
  (`Values/Records.swift:195`): `.queued`, `.placed(entry:)`, `.done(entry:answer:)`,
  `.unanswered(entry:reason:detail:)`. A model error settles as `.unanswered`, with `detail` a string holding the
  provider's error message (kit test `FoundationModelsTests.swift:140–144`). Read the answer:
  `harness.commit { tx in try await tx.entry(answerID)?.assistantMessage }`.
- `AssistantMessage` (`Values/Messages.swift:247`): `content`, `provider`, `model`, `usage`, `stopReason`
  (`.stop/.toolUse/.error/.aborted`), `errorMessage`, `duration`. Use `provider`/`model` for "which model answered" and
  `usage` for the audit log's token counts.
- **Retry on another provider (open question, unverified):** after `.unanswered`, the user entry is already in the
  transcript. Submitting again duplicates it. Candidates: `configure(model:)` and then submit with a different
  `requestId`, or `fork(at:)` the entry before the user message. Settle this with a test early.

## Streaming events

- `harness.watchEvents(conversation.id) -> AgentEventStream` (`Values/AgentEvent.swift:227`), elements are
  `[AgentEvent]` batches, one per commit, plus `.snapshot` first.
- `AgentEvent` (`Values/AgentEvent.swift:7–37`): `runStart/runEnd`, `turnStart/turnEnd`, `messageStart`,
  `messageUpdate(changes: [MessageChange], usage:)` with `MessageChange.textDelta(index:delta:)` (`:117`),
  `messageEnd(Entry)`, `toolExecutionStart/Update/End`, `submission(SubmissionRecord)`,
  `autoRetryStart(attempt:at:errorMessage:)`, `compactionStart/End`, `usageChanged`, `taskFailed`.
- Simpler alternative: `conversation.views()` → `ConversationView.streamingMessage` (`Values/ConversationView.swift:47`).
- Map these onto Zwei's own engine events; do not leak kit types out of the engine.

## Providers

There is **no Swift protocol for arbitrary providers**. Four ways in:

1. `models.register(CustomProvider)` `Models.swift:211` — pi-ai HTTP provider (OpenAI-compatible etc.).
2. `models.register(FoundationModelsProvider)` `FoundationModelsProvider.swift:107` — any FoundationModels `LanguageModel`.
3. `models.register(FauxProvider)` `Models.swift:230` — scripted, in-JS.
4. `models.unregister(_ id:)` `Models.swift:224` removes any of them.

### Built-in Apple providers (`FoundationModelsProvider.swift`)

- `FoundationModelsProvider(id: .apple, name: "Apple", models: [.onDevice(), .privateCloudCompute])` `:82`.
- `ModelRef.appleOnDevice` = `apple/on-device`, `.applePrivateCloudCompute` = `apple/private-cloud-compute` `:99–101`.
- `Model.onDevice(SystemLanguageModel = .default, id:)` `:46`, `.privateCloudCompute` `:51`,
  `Model(_ id:, name:, contextWindow:, model: some LanguageModel)` `:38` (custom/fake LanguageModel goes here),
  `Model.isAvailable` `:57`.
- Context window is read at register time: on-device `SystemLanguageModel.contextSize` (8,192 on OS 27), PCC
  `contextSize` (32,768); falls back to 4096 if 0 (`:65–70`).
- Errors become pi-ai-classified sentences (`message(for:)` `:488`): "The input exceeds the context window: …",
  "Rate limit reached: …", "Request timed out: …", "Private Cloud Compute quota limit reached until <ISO>: …",
  "Network error reaching Private Cloud Compute: …", "Guardrail violation: …", "The model refused: …".
  Retried in-request (`retry(for:)` `:449`): rate limit, timeout, PCC network/service unavailable, GenerativeError
  categories 2 and 3, unparsable output. Not retried: quota, overflow, refusal, guardrail.
- **Overflow plus compaction:** a context-overflow message makes pi-durable compact and retry rather than fail. On-device
  needs `Settings(compaction: .forContextWindow(8192))` or per-model
  `Settings.Compaction(modelOverrides: [.appleOnDevice: .forContextWindow(8192)])` (`Settings.swift:113–175`). Zwei wants
  "over 8K → Mac", so decide whether to pre-count tokens (`SystemLanguageModel.tokenCount(for:)`) and route before
  sending, or disable compaction (`Compaction(enabled: false)`) and treat overflow as a router failure.
- PCC requests are pre-counted with the on-device tokenizer, so an overflow is detected before the round trip
  (commit a2d267e).
- Tools whose JSON schema FM cannot express (untyped, type lists, oneOf/allOf) are silently not offered to Apple models
  (README "Limits"). Use plain typed objects.
- PCC needs Apple's managed entitlement in the app (README). The kit does not check for it. Without it, expect an
  unavailable or failed request (behaviour unverified).

### OpenAI-compatible custom provider (LM Studio, OpenRouter) — `Models.swift:319–520`

```swift
CustomProvider(id: "openrouter-zdr", name: "OpenRouter", baseURL: URL(string: "https://openrouter.ai/api/v1")!,
               api: .openAICompletions, apiKey: key, headers: [:],
               models: [.init(id: "anthropic/claude-sonnet-4.5", contextWindow: 200_000,
                              compat: ["openRouterRouting": ["data_collection": "deny", "zdr": true]])])
CustomProvider(id: "lmstudio", baseURL: URL(string: "http://<mac>.ts.net:1234/v1")!, api: .openAICompletions,
               apiKey: nil, models: [.init(id: "<model>", contextWindow: 32_768, compat: ["supportsDeveloperRole": false])])
```

- `CustomProvider.init(id:name:baseURL:api:apiKey:headers:oauth:catalog:models:)` `:492`. `Model.init(id:name:api:baseURL:reasoning:input:cost:contextWindow:maxTokens:headers:compat:thinkingLevelMap:other:)` `:366`.
- Headers: provider-level `headers` and per-model `headers`; `Settings.Stream.headers` go on every request.
- **Extra body fields / ZDR:** pi-ai's openai-completions builder does
  `if (model.compat?.openRouterRouting) body.provider = model.compat.openRouterRouting` (verified by grepping
  `Resources/pi-durable.js`, no base-URL gate). So `compat: ["openRouterRouting": [...]]` sets the OpenRouter `provider`
  object. `data_collection: "deny"` and `zdr: true` are OpenRouter field names from their docs; **I have not verified them
  against OpenRouter here.** Any other top-level field: `other: ["samplingParams": …]` or `compat.chatTemplateKwargs`.
  No generic "extra body" hook was found.
- A base URL containing `openrouter.ai` turns on OpenRouter compat automatically (reasoning format, session-affinity
  headers, attribution headers `HTTP-Referer` and `X-OpenRouter-Title` from `Runtime.Configuration.client.attribution`).
- The built-in `ModelRef.openRouter(_)` provider cannot carry `openRouterRouting`. Always use the custom provider, and
  let the engine refuse to register or send an OpenRouter model whose compat lacks it.
- Rate limits (429) and 5xx are retried inside pi-ai (`Settings.Stream.maxRetries`). A 402 spending-limit error should
  surface as a failed request, but **the exact message is unverified**.

### Fakes for tests (the "custom-provider hook")

Option A, recommended for the router and engine tests: one `FauxProvider` per route, with ids matching production
ids, so the real pi-durable loop runs:

```swift
let models = Models(builtinProviders: false, catalog: nil)
let pcc = FauxProvider(id: "apple", models: [.init(id: "on-device", contextWindow: 8192), .init(id: "private-cloud-compute", contextWindow: 32768)])
let lm  = FauxProvider(id: "lmstudio", models: [.init(id: "qwen")])
try await models.register(pcc); try await models.register(lm)
try await pcc.respond { messages, n in .error("Private Cloud Compute quota limit reached: test") }   // FauxProvider.swift:79
try await lm.append(.text("hi"))                                                                     // :64
```

- `FauxResponse.text`, `.error(message)` (`:137`, stopReason `.error`), `.toolCall(name, args)`; `tokensPerSecond:`
  paces streaming, so stop/abort can be tested. The responder gets only `(messages, callCount)`, not the model id, so
  use one FauxProvider per route, or one per model.
- Error text drives pi-ai's classification (overflow → compaction, rate limit → retry). Reuse the Apple strings above.
  In tests, set `Settings(retry: .init(enabled: false))` (kit test `HarnessTests.swift:182`) so failures surface at once.
- The zero-retention flag cannot be observed through faux. Have the engine record the provider config it chose, and
  assert on that.

Option B, wire-level tests for OpenRouter and LM Studio: `Runtime(configuration: .init(urlSessionConfiguration: cfg))`
with a `URLProtocol` mock, passed as `Models(runtime:)`. Copy `Tests/PiDurableKitTests/Support.swift:30–120`
(`MockServer`) and `NetworkTests.swift:9`. You can then assert on `body.provider.data_collection == "deny"`, headers and
the Authorization key. `Harness.open` must use the same runtime as the `Models`.

Option C, unverified: a Swift type conforming to FoundationModels `LanguageModel` (OS 27, implementable via
`LanguageModelExecutor`; see apple-apis.md), registered as `FoundationModelsProvider.Model("on-device", model: Fake())`.
This exercises the real Apple responder and its error mapping, and needs macOS 27 to run tests (this host is 27.2).
It is more work; use it only if Option A proves too loose.

## Tools (`Extensions/Tool.swift`, `Extensions/Extension.swift`)

```swift
struct SearchArgs: Decodable, Sendable { var query: String }
let gmailSearch = Tool("gmail_search", description: "…", parameters: .object(["query": .string("Gmail query")]),
                       replay: .safe) { (a: SearchArgs, call) in try await gmail.search(a.query) /* String | ToolResult | JSONValue */ }
let ext = Extension("zwei") { PromptSection("preamble", tag: false, text: "…"); gmailSearch; Hook.beforeTool { call, ctx in .allow } }
```

- `Tool.init<Args: Decodable & Sendable, Output: ToolOutput>(_ name:description:parameters:replay:executionMode:execute:)`
  `Tool.swift:112`; no-arg variant `:139`. `replay: .safe` for read-only tools, so they rerun after a crash.
  A thrown error becomes an error result for the model.
- `JSONSchema.object/string/integer/number/boolean/array(of:)` `Extensions/JSONSchema.swift:40–92`.
- `ToolResult.text(_:details:)` `:250`, `.terminating()` `:276`.
- Hooks (`Extension.swift`): `beforeTool` `:364` returns `.allow` or `.block(String)` (approval and read-cap
  enforcement); `afterTool` `:369` (rewrite a result, e.g. mark a tier); `beforeRequest` `:390` (last chance to
  inspect what goes to the model); `afterResponse` `:395` (audit: `AssistantMessage.provider/model/usage`). `HookContext`
  has `conversationId`, `taskId`, `models`, `memo`, `document`.
- Tool events reach the UI as `toolExecutionStart/End` (`ToolEventCall.toolName`, `callId`).
- Taint: tool output tier is Zwei's concern. Record it in the engine, e.g. from `afterTool` or the tool closure
  itself, into a conversation `Document`.

## Credentials / Keychain (`Auth/Credentials.swift`)

- `protocol CredentialStore { credential(for:), setCredential(_:for:), providers() }` `:59`.
- `.keychain(service:accessGroup:accessibility:synchronizable:)` `:78`. With `synchronizable: true`, items sync
  through iCloud Keychain and are forced to `.afterFirstUnlock` (`:134–141`). Generic-password items, one per provider,
  account = provider id, `kSecUseDataProtectionKeychain` (needs keychain entitlement and signing on macOS; in
  unsigned `swift test` the Keychain may fail, so use `InMemoryCredentialStore` in tests).
- `models.setAPIKey(_:for:)` `Models.swift:105`, `setCredential(.oauth(accessToken:refreshToken:expiresAt:), for:)` `:112`,
  `logout(from:)` `:183`.
- Gmail and X tokens are not model credentials. Zwei can reuse `KeychainCredentialStore` as a plain synced
  key-value store (`ProviderID("gmail")`), or write its own Keychain wrapper.

## Timeouts

- **Kit issue #4 (open):** `Runtime/Network.swift:29` sets `request.timeoutInterval = 60*60`, which overrides any
  `URLSessionConfiguration.timeoutIntervalForRequest`. A stalled stream can hang for an hour.
- `Settings.Stream(timeout: Duration)` (`Settings.swift:9`) is passed to pi-ai as `timeoutMs` for HTTP providers
  (the SDK-level timeout; whether it covers a stalled body mid-stream is unverified). The JS bridge for Apple models
  ignores `timeoutMs`; only the abort signal stops them (`JS/src/bridge/foundation-models.ts:87–257`).
- Therefore the engine needs its own watchdog per provider call: an idle or total timer on the event stream. On expiry,
  call `conversation.abort()` and record a timeout failure for the router. The Mac reachability check should be a
  separate short `URLSession` probe (e.g. GET `/v1/models`, 2–3 s), not a kit call.

## Other useful bits

- `Settings` (`Settings.swift:5`): `stream`, `retry` (`Retry(enabled:maxRetries:baseDelay:maxDelay:)` `:82`),
  `compaction`, `afterFailedRun: .keep|.continue|.withdraw` `:212`. Update live with `harness.updateSettings(_:)`.
- `Harness.open(telemetry:)` gives content-free spans. It is not a substitute for Zwei's audit log.
- `onReport:` callback → `HarnessReport` for logging failures.
- `PiDurable.thirdPartyNotices` must be shown in an acknowledgements screen (licence requirement, README "Licenses").

## Build probe on this host (macOS 27.2, Xcode 27.2 / 27B52, Swift 6.4.2)

Throwaway package: `/tmp/claude-501/zwei-notes/src/probe` (library target imports PiDurableKit, plus one swift-testing test).

| Command (run in probe/) | Result |
|---|---|
| `swift package resolve` | **fails**: `sandbox-exec: sandbox_apply: Operation not permitted`, because SwiftPM's manifest sandbox cannot nest inside the Claude sandbox |
| `swift package --disable-sandbox resolve` | **ok**, 2.8 s wall (fetched the kit, 982 objects) |
| `swift build --disable-sandbox` | **fails**: `unable to write manifest … XCBuildData/…/manifest.json … Operation not permitted` |
| `swift build --disable-sandbox --build-system native` | **fails**: I/O error on `…/Probe.build/output-file-map.json` |
| `swift test --disable-sandbox` | **fails**, same as build |
| `xcodebuild -scheme Probe -destination 'platform=macOS' -derivedDataPath /tmp/sandbox-xcode-501/… build` | **fails**: `Could not resolve package dependencies: permissionDenied` |

Root cause (verified with a 5-line Swift program): Foundation **atomic** writes (`Data.write(options: .atomic)`) fail
everywhere, because they stage through `getconf DARWIN_USER_TEMP_DIR` =
`/var/folders/89/mw6zfdsd1kjgcnyh_65y5hx80000gn/T/`, which the Claude sandbox does not allow for writing. Non-atomic
writes to the same folders succeed. SwiftPM, swift-build, xcodebuild and xcodegen all write atomically, so **no Swift
build or test can run inside this sandbox.** This is a blocker for agents, not a kit problem.

Fix (the user's decision): allow sandbox writes to `/private/var/folders/89/mw6zfdsd1kjgcnyh_65y5hx80000gn/` (the T and
C subfolders), or run builds outside the sandbox. Keep `--disable-sandbox` on `swift` commands while nested. Build
time and headless `swift test` are therefore **unverified** here. The kit's CI says a full macOS `swift test` run of
the kit "typically takes about two minutes" (`.github/workflows/ci.yml`), and runs headless on macOS (no simulator).
Tests that need the real on-device model are gated with `.enabled(if: SystemLanguageModel.default.isAvailable)`
(`Tests/PiDurableKitTests/FoundationModelsTests.swift:24`). Gate Zwei's tests the same way.
