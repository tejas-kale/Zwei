# Research: Gemini models and Decision-1 on AI Studio

Ticket: [#25](https://github.com/tejas-kale/Zwei/issues/25), for map [#24](https://github.com/tejas-kale/Zwei/issues/24). Researched 30 Nov 2026 against Google's own docs (AI Studio / Gemini API docs, now served from `aistudio.google.com/docs`; the old `ai.google.dev/gemini-api/docs` URLs 301 there) and Firebase docs.

## Answer

"Hydrogen" and "Neon" are **Gemini 4 Hydrogen** (`gemini-4-hydrogen`) and **Gemini 4 Neon** (`gemini-4-neon`); "3.8 Flash" is `gemini-3.8-flash`; **there is no Gemini 3.8 Flash-Lite text model** (the current Flash-Lite is `gemini-3.5-flash-lite`). Decision-1 (`gemini-decision-1`) is not a chat model but a scoring model behind a separate **Decisions API** (`POST /v1beta/decisions`) that returns calibrated probabilities over options you define, with zero output tokens, at $0.10 per 1M input tokens. On a billed project, prompts and responses are not used for training but are logged "for a limited period" (no number of days given). From Swift, the simplest path is plain `URLSession` against the REST API, because there is no official Swift GenAI SDK and Firebase AI Logic does not cover the Decisions API.

## 1. The models

| Name in the map | Exact model ID | Status | Context / max output | Thinking levels |
|---|---|---|---|---|
| 3.8 Flash Lite | **does not exist**; nearest is `gemini-3.5-flash-lite` | Stable | 1M in / 64K out | `minimal` (default), `low`, `medium`, `high` |
| 3.8 Flash | `gemini-3.8-flash` | Stable (updated Sep 2026) | 1,048,576 in / 65,536 out | `low`, `medium`, `high` (`minimal` errors) |
| Hydrogen | `gemini-4-hydrogen` | Stable (Nov 2026) | 1,048,576 shared; 65,536 out by default, up to 1,048,576 with long decode | `low`, `medium`, `high` (default), `xhigh` |
| Neon | `gemini-4-neon` | Stable (Nov 2026) | as Hydrogen | `low`, `medium`, `high` (default), `xhigh` |
| Decision-1 | `gemini-decision-1` | Not labelled; served on `v1beta` | 262,144 input; 0 output | none |

Sources: [Models](https://aistudio.google.com/docs/models), [gemini-3.8-flash](https://aistudio.google.com/docs/models/gemini-3.8-flash), [gemini-4-hydrogen](https://aistudio.google.com/docs/models/gemini-4-hydrogen), [gemini-4-neon](https://aistudio.google.com/docs/models/gemini-4-neon), [Choosing a model](https://aistudio.google.com/docs/choosing-a-model), [What's new](https://aistudio.google.com/docs/latest-model).

Positioning, per [Choosing a model](https://aistudio.google.com/docs/choosing-a-model):

- **Hydrogen** is the fast, cost-efficient default for everyday and agentic work. It is the recommended upgrade from 3.8 Flash ("cuts fabricated claims by more than 5x" against 3.8 Flash).
- **Neon** sits between Hydrogen and Carbon: deeper reasoning than Hydrogen, faster than Carbon. It needs the paid tier.
- **3.8 Flash** is now listed only as something to upgrade from. No shutdown date was found (see the Deprecations page).
- **3.5 Flash-Lite** is "fastest, lowest-cost general model for high-volume tasks". For pure labelling, routing or yes/no work, the page suggests Decision-1 instead.
- The only "3.8 Flash-Lite" on the models page is `gemini-3.8-flash-lite-tts`, a speech model.

All four chat models take text, image, video, audio and PDF and output text. All support function calling, structured outputs, code execution, Google Search/Maps grounding, URL context, file search, computer use, Batch, Flex and Priority. None support the Live API.

**Caching differs.** 3.8 Flash and 3.5 Flash-Lite support explicit context caching. Hydrogen and Neon support **implicit caching only**, with no explicit `cachedContents`. This matters for the "never-ending chat" context strategy still open on the map.

**Streaming** is not mentioned on the model pages. The [Streaming guide](https://aistudio.google.com/docs/streaming) streams Hydrogen in its examples, and [Firebase AI Logic's model list](https://firebase.google.com/docs/ai-logic/models) says text streaming and function calling are supported for the Gemini 4 and 3.x Flash models.

## 2. Prices (paid tier, USD per 1M tokens)

From [Pricing](https://aistudio.google.com/docs/pricing) and the model pages:

| Model | Input | Output (incl. thinking) | Cached input | Batch / Flex in / out | Free tier |
|---|---|---|---|---|---|
| `gemini-3.5-flash-lite` | 0.30 | 2.50 | 0.03 (+ $1.00/hr storage) | 0.15 / 1.25 | Yes |
| `gemini-3.8-flash` | 0.75 → **1.50 from 1 Jan 2027** | 3.75 → **7.50** | 0.075 → 0.15 (+ storage) | 0.375 / 1.875 → 0.75 / 3.75 | Yes |
| `gemini-4-hydrogen` | 1.50 | 7.50 | 0.075 | 0.75 / 3.75 | Yes (Standard, Priority) |
| `gemini-4-neon` | 3.00 | 15.00 | 0.15 | 1.50 / 7.50 | **No** |
| `gemini-decision-1` | 0.10 (all modalities) | n/a (0 tokens) | not available | Batch not supported | Yes |

- Priority tier costs about 1.8× Standard (Hydrogen $2.70 / $13.50; Neon $5.40 / $27.00).
- Google Search grounding: 5,000 requests a month free on the paid tier, shared across Gemini 3+ models. After that it costs $14 per 1,000, capped at 1,500 a day.
- Once 3.8 Flash's price doubles on 1 Jan 2027, it costs the same as Hydrogen. There is then no cost reason to keep it.
- Hydrogen also has a "Contributor" tier at half price whose data **is** used to improve products. Avoid it if training opt-out matters.

## 3. Rate limits

From [Rate limits](https://aistudio.google.com/docs/rate-limits):

- Limits apply **per Cloud project, not per API key**. Requests-per-day quotas reset at midnight Pacific.
- Tiers depend on spend on the linked billing account:
  - Free: no billing account linked.
  - Tier 1: billing account linked.
  - Tier 2: $100 spent and 3 days since the first payment.
  - Tier 3: $1,000 spent and 30 days since the first payment.
- `gemini-decision-1` limits:

  | Tier | RPM | TPM | RPD |
  |---|---|---|---|
  | Free | 200 | 50K | 10K |
  | Tier 1 | 1,500 | 1M | 50K |
  | Tier 2 | 5,000 | 4M | unlimited |
  | Tier 3 | 15,000 | 10M | unlimited |

- **RPM/TPM/RPD for the chat models are not printed in the docs.** The page points to the per-project dashboard at `aistudio.google.com/rate-limit`. Only Batch enqueued-token caps are published (Tier 1: 3M for 3.8 Flash and Hydrogen, 5M for Neon, 10M for 3.5 Flash-Lite).

## 4. Decision-1 and the Decisions API

From [gemini-decision-1](https://aistudio.google.com/docs/models/gemini-decision-1) and the [Decisions API guide](https://aistudio.google.com/docs/decisions-api).

- **Endpoint:** `POST https://generativelanguage.googleapis.com/v1beta/decisions`, authenticated with the `x-goog-api-key` header. SDK call: `client.decisions.create(...)` in Python, `ai.decisions.create(...)` in JS, needing SDK 3.2 or later. It is not on the generic Libraries page and not in Firebase AI Logic.
- **Request:**
  - `model`: `"gemini-decision-1"`.
  - `input`: shared context. A string or content blocks of type `text`, `image`, `audio`, `video` or `document` (PDF).
  - `questions`: a map of 1–1,000 keyed questions. Each question has a `type` and `instructions` (text only).
- **Question types** (the type strings appear literally like this in the docs):
  - `"noul"`: yes/no.
  - `"choice"`: `criteria` is a map of option key to description, with 2–255 options.
  - `"score"`: `criteria` is an ordered list of levels, 2–255 (2–10 recommended).
- **Response:**
  - `answers`, keyed like the questions:
    - `noul`: a probability from 0.01 to 0.99, plus `confidence`.
    - `choice`: `choice`, `probabilities` and `confidence`.
    - `score`: `score`, `legend`, `probabilities` and `confidence`.
  - `usage`, with `total_output_tokens` always 0.
  - Safety blocks return HTTP 400.
- **Latency:** described as "low-latency", with one prefill pass and no decoding. Latency is "nearly flat" as you add questions. **No millisecond figures are published.**
- **Cost:** $0.10 per 1M input tokens. Shared input is billed once per request, and each question adds its own instruction tokens. Example: routing a 2,000-token context costs about $0.0002 per turn.
- **Not supported:** caching, Batch, Flex, Priority and streaming. Streaming is not mentioned at all.
- **Routing:** Google lists "routing a request to a model, queue, agent or tool" as a use case. **It does not route by itself.** It gives no built-in model router and no LLM-routing example. Zwei would need its own setup:
  1. Send one `choice` question whose option keys are the model IDs (for example `gemini-3.5-flash-lite`, `gemini-4-hydrogen`, `gemini-4-neon`), with `criteria` describing when to use each.
  2. Read back `choice` and `confidence`.
  3. Call the chosen model through the normal generation API.
  4. Escalate to a stronger model when `confidence` falls below a threshold. This step is our design, not Google's documented pattern.

## 5. Paid AI Studio terms: retention and training

From the [Gemini API Additional Terms](https://aistudio.google.com/docs/terms), effective 23 Mar 2026:

- **"Paid" means** the API key's Cloud project is linked to an active Cloud Billing account. In AI Studio, any account with such a project, or a Workspace enterprise account, counts as paid even when using free features.
- **Paid Services:** Google does not use prompts or responses to improve its products. They are processed under the Data Processing Addendum, with Google as a processor. They are logged "for a limited period of time" only for abuse detection, safety and security, and legal requirements. **No number of days is stated**, and no zero-data-retention option is offered. Data may be cached in any country where Google has facilities.
- **Unpaid Services:** data is used for training and product improvement, and human reviewers may read it.
- **EEA, Switzerland and UK:** the paid data terms also apply to unpaid use. API clients made available to users there must use Paid Services only.
- **Age:** you must be 18 or over, and the client must not be aimed at under-18s.
- The pricing page confirms "Used to improve our products: No" on the paid tier for every model above, except Hydrogen's Contributor tier.

## 6. Calling it from Swift on iOS and macOS

- **There is no official Google GenAI SDK for Swift.** The [Libraries page](https://aistudio.google.com/docs/libraries) lists Python, JS/TS, Go, Java and C#. The old `generative-ai-swift` is "not actively maintained" and was deprecated on 30 Nov 2025, with Firebase AI Logic as its stated replacement.
- **Firebase AI Logic** ([get started, iOS](https://firebase.google.com/docs/ai-logic/get-started?platform=ios)):
  - Uses the `FirebaseAILogic` product of `firebase-ios-sdk` (v12.5.0 or later) and targets iOS 15+ and macOS 12+.
  - Calls `FirebaseAI.firebaseAI(backend: .googleAI())` for the AI Studio backend.
  - Lists `gemini-3.8-flash`, `gemini-4-hydrogen`, `gemini-4-neon` (billing required) and `gemini-3.5-flash-lite`.
  - Enforces App Check.
  - **Does not list `gemini-decision-1` or the Decisions API.**
- **REST surfaces** ([API reference](https://aistudio.google.com/docs/api-reference)):
  - The **Interactions API** (`POST /v1beta/interactions`, with `"stream": true` for SSE) is recommended for new projects. Its stream sends events such as `step.start`, `step.delta` and `interaction.completed`. Function-call arguments arrive as `arguments_delta`, the interaction ends with `requires_action`, and you continue with `previous_interaction_id` plus a `function_result`.
  - `generateContent` and `streamGenerateContent` are labelled **legacy but still supported**.
  - There is no OpenAI-compatible endpoint on that page.
- **Recommendation for Zwei:** a small hand-written `URLSession` client in `ZweiCore`, shared by iPhone and Mac. It would:
  - stream chat turns over SSE from the Interactions API, using `URLSession.bytes(for:)` and parsing `data:` lines;
  - send one plain JSON POST per turn to `/v1beta/decisions` for routing;
  - keep the paid API key in the Keychain.

  This is the only single path that covers both the chat models and Decision-1. It also avoids a Firebase dependency in a single-user app.

  The trade-off is that the key lives on the device. That is acceptable for a personal app, but not for a distributed one, where Firebase AI Logic plus App Check, or a server proxy, would be needed. This recommendation is our judgement, not a Google statement.

## Could not verify

- **"Gemini 3.8 Flash Lite"** is not in any Google doc. It is either a misremembering of `gemini-3.5-flash-lite` or of `gemini-3.8-flash-lite-tts`, which is a speech model.
- **Per-model RPM/TPM/RPD for the chat models** are not published in the docs. They are only shown in the AI Studio rate-limit dashboard for the project.
- **The length of paid-tier log retention**: the terms say only "a limited period of time".
- **Decision-1:** no latency figures and no streaming support. Its preview/stable status is unlabelled, though it is on `v1beta`.
- **A shutdown date for `gemini-3.8-flash`**: none found on the pages read. The Deprecations page was not read.
- Whether the Interactions API supports every model listed: its examples use Hydrogen, and the per-model pages do not mention streaming.
