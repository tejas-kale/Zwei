# Gemini as a PiDurableKit provider

Research for issue #26 (child of map #24). Date: 30 November 2026.

## Short answer

The kit already speaks Gemini: its JavaScript layer bundles pi-ai's `google-generative-ai` adapter, which streams `streamGenerateContent`, sends tools as `functionDeclarations`, and carries thought signatures. Zwei needs no new transport, only a `CustomProvider` with `api: .googleGenerativeAI` pointed at `https://generativelanguage.googleapis.com/v1beta` and its own model list, plus routing and error classification in `ChatEngine`. **Explicit context caching is not reachable**: the adapter never sets `cachedContent`, and the kit gives the host no hook on the request payload. That matters less than it sounds, because Gemini 4 models (Hydrogen, Neon) support implicit caching only, which works automatically if the prompt prefix stays stable. For a chat that never ends, the kit offers automatic and manual **compaction** (summarise older entries, keep recent ones verbatim) with a `beforeCompact` hook to supply Zwei's own summary; it offers no long-term memory, no retrieval of compacted entries, and no sync, so each device compacts its own copy.

## Sources

- PiDurableKit fork `tejas-kale/PiDurableKit`, pinned at `4e1120bbdc7c5329a2f3c05a22bec4b9c9a076bb` (`Packages/ZweiCore/Package.swift:18`). Read from the checkout at `Packages/ZweiCore/.build/checkouts/PiDurableKit` (its `.git/HEAD` is that commit). Kit paths below are relative to it.
- The kit's JavaScript bundle pins `@earendil-works/pi-ai` and `@earendil-works/pi-durable` at 1.4.0 (`JS/package.json`, `JS/src/versions.ts`). pi-ai's readable source was read from the npm tarball `@earendil-works/pi-ai@1.4.0` (paths prefixed `pi-ai/`). The minified bundle `Sources/PiDurableKit/Resources/pi-durable.js` contains the same adapter (it includes the adapter's unique error string "Custom fetch is not supported by the Google Generative AI adapter" and the same `onPayload` → `generateContentStream` sequence).
- Bundled pi-durable docs: `Sources/PiDurableKit/Resources/Documentation/pi-durable/README.md` (shortened to `pi-durable/README.md`).
- Zwei at `7b98225` (paths relative to `Packages/ZweiCore/Sources/ZweiEngine/`).
- Gemini API docs (Google AI Studio, read 30 November 2026): [caching (generateContent)](https://aistudio.google.com/docs/caching.md?generate-content=true), [thought signatures (generateContent)](https://aistudio.google.com/docs/thought-signatures.md?generate-content=true), [What's new in Gemini 4 Hydrogen](https://aistudio.google.com/docs/whats-new-gemini-4-hydrogen.md), [Gemini 4 Hydrogen model page](https://aistudio.google.com/docs/models/gemini-4-hydrogen), [models](https://aistudio.google.com/docs/models), [deprecations](https://aistudio.google.com/docs/deprecations.md). `ai.google.dev/gemini-api/docs/*` now redirects (301) to these.
- Earlier research: `docs/research/2026-11-29-pidurablekit-scheduling.md` on branch `research/pidurablekit-scheduling` (#17).

## 1. How the kit talks to providers today

- **All model calls go through pi-ai inside JavaScriptCore.** `Models` is "a pi-ai `Models` collection of providers and their credentials"; every built-in pi-ai provider, Google included, is registered by default (`Sources/PiDurableKit/Models.swift:4-14`, `34-52`). HTTP goes through a `fetch` polyfill over `URLSession` (`JS/src/runtime/fetch.ts:1`, `383`).
- **Custom providers** are pi-ai `createProvider` entries: an id, base URL, a wire API, an API key and models (`CustomProvider` at `Models.swift:310-519`, fields at `409-424`; `register(_:)` at `210-213`). The wire APIs include `googleGenerativeAI = "google-generative-ai"` and `googleVertex` (`Models.swift:335-336`). Per-model fields cover `reasoning`, `contextWindow`, `maxTokens`, `cost`, `thinkingLevelMap`, and any other pi-ai `Model` field via `other` (`Models.swift:343-364`).
- **Swift-side providers** exist only as `FauxProvider` (tests) and `FoundationModelsProvider` (Apple); neither is a general hook for a hand-written HTTP provider.
- **Zwei turns built-ins off.** `ChatEngine.open` creates `Models(credentials:, builtinProviders: false, catalog: nil, …)` because the kit's own OpenRouter provider "cannot carry the zero-retention routing" (`ChatEngine.swift:190-191`). It registers OpenRouter as a `CustomProvider` with `api: .openAICompletions` (`OpenRouter.swift:81-85`), plus LM Studio and Apple (`ChatEngine.swift:199-214`). "The kit sends a custom provider's own key, not one from its credential store", so the engine re-registers the provider when the key changes (`OpenRouter.swift:78-80`; `ChatEngine.swift:319-326`).
- **Per-call model choice.** Each reply's call sets the conversation's model with `AgentChange(model: ModelRef(provider:modelId:))` before submitting (`ChatEngine.swift:1431-1437`), so per-turn routing (Decision-1) fits the existing shape.
- **Run policy.** Zwei opens the harness with `stream: maxRetries 0`, durable retry off, compaction off for small-window models, and 50 ms partial commits (`ChatEngine.swift:425-441`). The engine, not the kit, retries and falls back (`Router.swift:4-16`).

## 2. What the Gemini adapter already does (pi-ai 1.4.0)

| Need | In the adapter | Evidence |
|---|---|---|
| Endpoint and auth | Google's `@google/genai` SDK; base URL from the model, API key from the provider | `pi-ai/dist/api/google-generative-ai.js:1`, `270-284`; built-in provider base URL `https://generativelanguage.googleapis.com/v1beta` at `pi-ai/dist/providers/google.js:6-12` |
| Streaming | `client.models.generateContentStream`, emitting text, thinking and tool-call events per chunk | `google-generative-ai.js:49-187` |
| Function calling | Tools sent as `functionDeclarations` with `parametersJsonSchema`; mode `VALIDATED` for Gemini 3+ when tools are strict, else `AUTO`/`ANY`/`NONE` | `google-generative-ai.js:296-310`; `pi-ai/dist/api/google-shared.js:335-384` |
| Tool-call ids | Kept from Gemini, or generated when absent or duplicated; ids sent back for Gemini 3+ | `google-generative-ai.js:137-149`; `google-shared.js:125-136`, `227-236` |
| Thought signatures | Captured from any part, including empty text parts; echoed back only when the earlier message came from the **same provider and model** | `google-generative-ai.js:96-115`, `148`; `google-shared.js:102-121`, `186-236` |
| Thinking | `thinkingLevel` for Gemini 3 Pro/Flash and Gemini 4+; levels limited to minimal/low/medium/high | `google-shared.js:19-63` |
| Usage and cost | `cachedContentTokenCount` reported as `cacheRead`; cost from the model's `cost` | `google-generative-ai.js:169-186` |
| Context overflow | Gemini's "input token count … exceeds the maximum" is recognised as overflow, so pi-durable compacts and retries once | `pi-ai/dist/utils/overflow.js:14`, `43`; `pi-durable/README.md:584` |
| Explicit caching | **Not supported**: `buildParams` never sets `cachedContent`; `cacheRetention` and `sessionId` are ignored by this adapter | `google-generative-ai.js:285-336` |

Gemini's own rules that this lines up with:

- Thought signatures are mandatory for function calling on Gemini 3 and 4; a missing one is a 400. "Only current turn is required; we don't validate on previous turns." A signature may come "in a part with an empty text content part", so the stream must be read to the finish reason ([thought signatures](https://aistudio.google.com/docs/thought-signatures.md?generate-content=true)). The adapter does both.
- Gemini 4 Hydrogen is available "across both GenerateContent and the Interactions API"; it rejects `minimal` thinking and out-of-range `temperature`/`top_p`/`top_k` ([What's new in Hydrogen](https://aistudio.google.com/docs/whats-new-gemini-4-hydrogen.md)).

## 3. What Zwei must add

1. **A Gemini `CustomProvider`** (`id` e.g. `gemini`, `baseURL` `https://generativelanguage.googleapis.com/v1beta`, `api: .googleGenerativeAI`, `apiKey` from the Keychain), re-registered on key change as OpenRouter is (`OpenRouter.swift:78-85`; `ChatEngine.swift:319-326`). Not the built-in `google` provider: Zwei keeps `builtinProviders: false` (`ChatEngine.swift:190-191`), and the bundled catalog lacks the target models anyway.
2. **Explicit model entries.** pi-ai 1.4.0's Google catalog has `gemini-3.8-flash` and `gemini-4-argon` but **not** `gemini-4-hydrogen` or `gemini-4-neon` (`pi-ai/dist/providers/data/google.json`, keys listed). Each model needs `reasoning: true`, `contextWindow: 1_048_576`, `maxTokens`, `cost` (with `cacheRead`) and a `thinkingLevelMap` that maps `minimal` to `nil` for Hydrogen ([model page](https://aistudio.google.com/docs/models/gemini-4-hydrogen)). Hydrogen's documented `xhigh` level cannot be sent: pi-ai only accepts minimal/low/medium/high (`google-shared.js:19-31`).
3. **"3.8 Flash Lite" does not exist as a text model.** The models and deprecations pages list only `gemini-3.8-flash-lite-tts` (text-to-speech) and `gemini-3.8-flash` ([models](https://aistudio.google.com/docs/models), [deprecations](https://aistudio.google.com/docs/deprecations.md)). The map's model list needs correcting before Decision-1 routes are written.
4. **Router and error classification.** `Router` knows only Apple, local Gemma, LM Studio and OpenRouter (`Router.swift:55-77`, `118-193`), and `failureReason` classifies by OpenRouter's or Apple's wording (`ChatEngine.swift:1221-1238`). Gemini's 429 and quota errors need their own classifier; the exact text pi-ai produces for them (`formatProviderError`) was not checked against a live call.
5. **Zero-retention gate and audit.** `ZeroRetentionGate` treats anything not named OpenRouter as permitted, and marks only Apple, LM Studio and local as zero-retention (`OpenRouter.swift:159-175`). With privacy tiers dropped this may simply go, but until then Gemini calls would be logged as not zero-retention.
6. **Stream timeout.** Kit issue #4 (an hour-long request timeout) still applies; Zwei's own watchdog covers engine-driven calls (see #17's findings). Nothing Gemini-specific is needed.

## 4. Context caching

- **Implicit caching works with no code**, on Gemini 2.5 and newer: the shared prefix is discounted automatically, best effort, up to 24 hours. Minimum prompt is 4,096 tokens for Gemini 4 and 3.8 Flash. Discount is 95 % on Gemini 4 and 90 % on 3.8 Flash. On Gemini 4, "a new turn must add at least 2,050 tokens before the full previous request is cached". Changing `thinking_level` invalidates the whole cache; adding, removing or reordering tools invalidates the system instruction and history ([caching](https://aistudio.google.com/docs/caching.md?generate-content=true)).
- **The kit already keeps the prefix stable**: system sections and tool changes are stored as positional entries and "only what changed is sent again, which keeps provider prompt caches warm"; a section that changes every time, such as the current time, defeats that (`pi-durable/README.md:378`). Zwei's prompt sections are static text today (`ChatEngine.swift:226-237`).
- **Explicit caching is not reachable and mostly moot.** The adapter never sends `cachedContent` (`google-generative-ai.js:285-336`). The adapter's `onPayload` callback could add it, but the kit exposes no such hook to the host: Swift hooks are `beforeTool`, `afterTool`, `onYield`, `beforeRequest` (messages only), `afterResponse`, `afterTools` and `beforeCompact` (`Sources/PiDurableKit/Extensions/Extension.swift:334-357`). Explicit caching is also "not supported for Gemini 4 models", and "implicit caching doesn't apply when a request uses an explicit cache" ([caching](https://aistudio.google.com/docs/caching.md?generate-content=true)). It would only help on Gemini 3.x, and would need a kit change (a fork patch to pass `cachedContent` through `Settings.Stream` or a request hook).
- **Routing works against caching.** Implicit caches are per model, so a turn that switches between Flash and Hydrogen starts uncached on the new model. Thinking-level changes per turn also reset the cache. Decision-1 should weigh this.
- **Cache hits are visible**: `cacheRead` in usage (`google-generative-ai.js:169-176`), summed in `pi.usage` (`pi-durable/README.md:584`).

## 5. Compaction for a chat that never ends

What the kit offers:

- **Automatic compaction** in `Settings.Compaction`: `reserveTokens` (above `contextWindow − reserve`, the next request waits for a compaction), `keepRecentTokens` (kept verbatim), `backgroundTokens` (start earlier in the background), and per-model `modelOverrides` (`Sources/PiDurableKit/Settings.swift:112-123`; defaults 16,384 / 20,000 / 32,768 at `pi-durable/README.md:566-580`). `forContextWindow(_:)` scales them for small windows (`Settings.swift:169-175`).
- **Manual compaction**: `Conversation.compact(instructions:)` returns a task to wait on; the conversation keeps working meanwhile (`Sources/PiDurableKit/Conversation.swift:121-127`; `pi-durable/README.md:552-563`).
- **Overflow recovery**: a provider's context-too-long error triggers one compact-and-retry (`pi-durable/README.md:584`), and Gemini's error is recognised (section 2).
- **Own summaries**: the `beforeCompact` hook receives the entries and messages to be summarised and the first entry kept, and can decline or return Zwei's own summary text (`Extension.swift:311-330`, `406-412`). This is the seam for SoMem/GrepMem-style memory: write topic notes as a side effect and return a summary that points to them.
- **Working-context shaping**: `beforeRequest` can rewrite the messages of each request (`Extension.swift:390-393`), so a memory "core" could be injected per turn. Doing so near the start of the prompt would break implicit caching (section 4); appended near the end it would not.
- **History is kept**: a compaction appends a `pi.compaction` entry and "older entries stay in storage" (`pi-durable/README.md:552`; `Document.swift:179-195`).

What is missing:

- **Defaults suit a 1M window poorly.** With 1,048,576 tokens and the default reserve, compaction would start near a million tokens, paying for nearly that much input every turn until then. Zwei must choose a far lower working-context budget itself (for example via `modelOverrides`, or a `beforeRequest` trim). How much is a design decision for the "context strategy" open item in #24.
- **No retrieval of compacted entries.** Nothing searches or reloads them; a grep tool over the log (GrepMem) or topic notes (SoMem) must be built in Zwei.
- **No sync.** Kit state is per device and never synced (`ChatEngine.swift:25`). Each device compacts its own copy, so summaries can differ between iPhone and Mac. A device with no working state rebuilds the conversation by appending the whole synced chat history (`ChatEngine.swift:1452-1458`); for a never-ending chat that first request would overflow and force a compaction. Summaries and memory must therefore live in Zwei's synced store, not only in the kit.
- **Which model writes the summary** was not verified; the README says only that summarisation spend counts in `pi.usage` (`pi-durable/README.md:584`). A `beforeCompact` hook that writes its own summary sidesteps the question.

## 6. Risks

- **Fallback mid-turn.** Thought signatures are echoed only for the same provider and model (`google-shared.js:186-236`); a call that falls back to another Gemini model after a tool round in the same turn sends function calls without signatures, which Gemini rejects with a 400 for the current turn ([thought signatures](https://aistudio.google.com/docs/thought-signatures.md?generate-content=true)). Zwei's router can fall back mid-reply (`Router.swift:7-16`). Either never switch models within a turn, or patch pi-ai to send Google's documented dummy signature `skip_thought_signature_validator`. Not tested.
- **generateContent is labelled legacy** in Google's docs index in favour of the Interactions API, with no shutdown date ([llms.txt](https://aistudio.google.com/llms.txt), [deprecations](https://aistudio.google.com/docs/deprecations.md)). pi-ai 1.4.0 speaks only generateContent. Worth watching; not urgent.
- **Catalog drift.** New Gemini models need an app release (explicit model list) unless Zwei re-enables a catalog for its custom provider (`CustomProvider.catalog`, `Models.swift:419-423`), which was not tested with `builtinProviders: false`.

## Not verified

- No live Gemini call was made; everything above is from source and docs.
- The exact error text pi-ai produces for Gemini 429, quota and safety blocks.
- Whether `CustomProvider.catalog: "google"` works when built-in providers are off.
- Explicit-cache minimum token counts and storage prices (the caching page defers to the pricing page).
