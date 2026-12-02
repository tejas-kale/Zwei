# Gemini spend and rate limits on AI Studio

Research for [#37](https://github.com/tejas-kale/Zwei/issues/37). Read on 2 December 2026. None of the pages gave a last-updated date.

## Answer

You can cap spend without a server: set a **monthly project spend cap** in AI Studio, and rely on the **billing-account tier cap** as a backstop. Both are set by hand in the console, and the project cap can overshoot for about 10 minutes. Rate limits apply **per project**. AI Studio publishes figures only for Decision-1, so the chat models' RPM/TPM must be read from the AI Studio dashboard. A 429 is a standard `google.rpc` error. There is **no API-key-callable usage or cost endpoint**, so Zwei can only show spend that it **estimates itself** from the token counts in each response, multiplied by the published prices.

## 1. Caps and alerts

| Control | Where | Behaviour | Source |
|---|---|---|---|
| **Project spend cap** (experimental) | AI Studio > Spend > "Monthly spend cap". Needs project editor, owner or admin. | Monthly dollar limit per project. Overages possible for "around a 10 minute latency period". Batch jobs and agent sessions can run past it. | [AI Studio billing][billing], [Google blog, 16 Mar 2026][blog] |
| **Billing-account tier cap** | System-set per tier | Tier 1 $250/month, Tier 2 $2,000, Tier 3 $20,000–$100,000+. When reached, service pauses for **all** linked projects until the 1st of the next month. Raise it via form. | [AI Studio billing][billing] |
| **Spend-based rate limit** | Automatic | Rolling 10-minute spend window: Tier 1 $10, Tier 2 $200, Tier 3 $200. Returns `429 RESOURCE_EXHAUSTED`. | [Rate limits][rl] |
| **Prepay balance** | AI Studio > Billing | Default plan for new users. Minimum top-up $5, maximum balance $5,000, optional auto-reload with a monthly auto-charge limit. At $0, all keys on the billing account fail with **HTTP 402** (`payment_required`, do not retry). | [AI Studio billing][billing], [API errors][errors] |
| **Cloud Billing spend-cap budget** | Cloud console or Budget API | Gemini API is an eligible service (`AEFD-7695-64FA`). One project and one service per budget, monthly. Emails billing admins and project owners at 50%, 80%, 100% and on enforcement (fixed thresholds). Enforcement "isn't instant", and overages are billed. | [Spend cap budgets][caps] |
| **Ordinary Cloud budget** | Cloud console | Alerts only, never blocks. | [Spend cap budgets][caps] |

Two points:
- The AI Studio pages don't mention budget alerts. The alert emails come from the Cloud Billing spend-cap budget, which is the same mechanism managed from Cloud Billing.
- Neither source says which HTTP status a **project** spend cap returns. Expect a 429 (the rate-limits page puts spend limits under 429) or a 403. Treat this as **unverified**.

## 2. Rate limits

- Dimensions are RPM, **input** TPM and RPD. Exceeding any one causes a 429. Limits are **per project, not per key**. RPD resets at midnight Pacific. ([Rate limits][rl])
- Tiers: Free; Tier 1 (billing linked); Tier 2 ($100 paid + 3 days); Tier 3 ($1,000 paid + 30 days). Upgrades are automatic: Free to Tier 1 is instant, later upgrades take about 10 minutes. ([Rate limits][rl])
- **Decision-1 (`/v1beta/decisions`)**, the only model with a published table:

  | Tier | RPM | TPM | RPD |
  |---|---|---|---|
  | Free | 200 | 50,000 | 10,000 |
  | Tier 1 | 1,500 | 1,000,000 | 50,000 |
  | Tier 2 | 5,000 | 4,000,000 | Unlimited |
  | Tier 3 | 15,000 | 10,000,000 | Unlimited |

- **`gemini-3.5-flash-lite`, `gemini-4-hydrogen`, `gemini-4-neon`**: no RPM/TPM/RPD figures published. The doc points to the [AI Studio rate-limit dashboard](https://aistudio.google.com/rate-limit), which shows each project's live limits and progress. Only Batch enqueued-token limits are published (Tier 1 / 2 / 3):
  - 3.5 Flash-Lite: 10M / 500M / 1B
  - Hydrogen: 3M / 400M / 1B
  - Neon: 5M / 500M / 1B
- Priority inference gets 0.3× the standard limits. Google says that "specified rate limits are not guaranteed". Paid-tier increases go through a form. ([Rate limits][rl])
- For a single-user app on Tier 1, Decision-1's 1,500 RPM is far above need. The binding limit is more likely the **$10 per 10 minutes** spend-rate limit or the **$250/month** tier cap.

## 3. What a 429 looks like

- **generateContent / Decisions (Google RPC style)**: HTTP 429 with body `{"error": {"code": 429, "message": …, "status": "RESOURCE_EXHAUSTED", "details": [...]}}`. Each `details` entry has an `@type`, such as `type.googleapis.com/google.rpc.ErrorInfo` (required by [AIP-193][aip]), `google.rpc.QuotaFailure` or `google.rpc.RetryInfo`.
  - **Secondary source only** ([Google AI forum][forum]): Gemini 429s often carry `QuotaFailure` with a `quotaId` such as `GenerateRequestsPerDayPerProjectPerModel-FreeTier` and a model dimension, plus `RetryInfo.retryDelay`. Some 429s carry no details at all ("Resource has been exhausted (e.g. check quota)"), and `retryDelay` has been seen to be too short.
  - No official page documents a `Retry-After` header.
- **Interactions API**: errors use `{"error": {"code": "<snake_case>", "message": …}}`. Streaming errors arrive as an SSE event with `event_type: "error"`. There are three 429 codes ([API errors][errors]):
  - `rate_limit_exceeded`: per-minute or per-second limit, back off.
  - `quota_exceeded`: daily quota, wait for the reset.
  - `too_many_requests`: back off.
- **Handling** ([troubleshooting][ts]):
  - Retry 429, 408 and 5xx with exponential backoff (1s, 2s, 4s, 8s) plus jitter, and cap the number of retries.
  - Never retry 402. The 403s (verification, payment needed, leaked key, suspension) are also non-retryable.
  - Suggested rule for Zwei: honour `RetryInfo.retryDelay` when it is present but never wait less than the backoff step. Treat `quota_exceeded` or a per-day `quotaId` as "stop until tomorrow", not "retry".

## 4. Reading usage or cost back

- **Per response, yes (tokens only).**
  - `generateContent` returns `usageMetadata`: `promptTokenCount`, `cachedContentTokenCount`, `candidatesTokenCount`, `thoughtsTokenCount`, `toolUsePromptTokenCount`, `totalTokenCount`, per-modality details and `serviceTier`. ([generateContent reference][gc])
  - Interactions returns `usage`: `total_input_tokens`, `total_output_tokens`, `total_thought_tokens`, `total_cached_tokens`, `total_tool_use_tokens`, `total_tokens`. ([Tokens][tokens])
  - **No cost field** in either.
- **Account-level usage or cost, not with an API key.**
  - AI Studio has Usage, Cost (daily per project, filterable by model) and Rate-limit dashboards, but no documented API. Cost graphs lag up to 24 hours. ([billing][billing], [blog][blog])
  - The Cloud Billing Budget API (`billingbudgets.googleapis.com/v1`) can create, read and lift spend caps, and reports `spendCap.outputState` (`CONFIGURED` / `ENFORCED` / `AWAITING_NEXT_PERIOD`). It needs an **OAuth bearer token** with billing permissions, not an API key, and its sample responses show no current-spend amount. ([Budget API][capsapi])
  - Detailed cost is in the Cloud Billing Reports console.
  - None of these is reachable from a serverless app holding only an AI Studio key without adding Google OAuth with billing scopes.
- **Implication for Zwei:** keep a local ledger. For each call, record the model, the `usageMetadata` / `usage` token counts and Decision-1 input tokens. Multiply by the price table from #25 and show the result as an **estimate**, with a "see AI Studio for actual" link. Set the real hard stop as an AI Studio project spend cap.

## Sources

[rl]: https://aistudio.google.com/docs/rate-limits
[billing]: https://aistudio.google.com/docs/billing
[ts]: https://aistudio.google.com/docs/troubleshooting
[errors]: https://aistudio.google.com/docs/api-errors
[tokens]: https://aistudio.google.com/docs/tokens
[gc]: https://aistudio.google.com/api-reference/generate-content
[blog]: https://blog.google/innovation-and-ai/technology/developers-tools/more-control-over-gemini-api-costs/
[caps]: https://docs.cloud.google.com/billing/docs/how-to/budgets-spend-caps
[capsapi]: https://docs.cloud.google.com/billing/docs/how-to/budget-api-spend-cap
[aip]: https://google.aip.dev/193
[forum]: https://discuss.ai.google.dev/t/429-errors-despite-waiting-after-retrydelay/96899

- AI Studio, Rate limits: https://aistudio.google.com/docs/rate-limits
- AI Studio, Billing: https://aistudio.google.com/docs/billing
- AI Studio, API troubleshooting: https://aistudio.google.com/docs/troubleshooting
- AI Studio, API errors: https://aistudio.google.com/docs/api-errors
- AI Studio, Tokens: https://aistudio.google.com/docs/tokens
- AI Studio, generateContent reference: https://aistudio.google.com/api-reference/generate-content
- Google blog, "Giving you more transparency and control over your Gemini API costs" (16 Mar 2026)
- Cloud Billing, Manage spend cap budgets: https://docs.cloud.google.com/billing/docs/how-to/budgets-spend-caps
- Cloud Billing, Budget API for spend caps: https://docs.cloud.google.com/billing/docs/how-to/budget-api-spend-cap
- AIP-193 Errors: https://google.aip.dev/193
- Google AI developer forum (secondary, used only for the observed 429 body shape)
