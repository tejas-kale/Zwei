# 0001: One bot, a privacy gate, a model router and workflows it writes itself

> **Superseded by [0003: Single-chat pivot](0003-single-chat-pivot.md)** on 2026-12-02.

Status: superseded by 0002 on 2026-11-29 (server design parked; privacy tiers, taint rule and audit log carry over). Originally decided 2026-11-28. Builds on the handoff of the same date (Pi Durable on an always-on server, own app as the channel).

## What changes from the handoff

| Before | Now |
|---|---|
| Eight bots, one conversation each | **One bot** I talk to; each job it takes on runs as a child conversation (a "workflow") under the same harness |
| Model chosen per bot by hand | **Model router** in code picks the model per step from (privacy tier × kind of work) |
| Nothing on privacy | **Privacy gate** labels every step before any model sees it; private steps never leave allowed models |
| Bots' behaviour written by me | **Workflow builder** (Opus 5.5 over OpenRouter, zero retention) turns a request into a typed workflow document that I approve once |
| First bot: Berlin Advisor (candidate) | First workflows: **Personal Project Manager** |
| Mentor gate before building | Dropped: the charter no longer exists |

## Decisions

| # | Decision | Settled as |
|---|---|---|
| 1 | What may P1 data touch | Cloud models with zero data retention (ZDR) only |
| 2 | Route for all cloud calls | OpenRouter, every request with `provider.zdr: true`. Fallback only within OpenRouter's ZDR endpoint list. Replaces "Anthropic API direct", which keeps data 30 days and grants ZDR only by case-by-case approval |
| 3 | P2 data | Local model. If the step needs more than it can do, the bot asks me before each cloud (ZDR) call, showing what would be sent |
| 4 | Classifier's job | Typed text defaults to P1; the classifier only decides whether to escalate to P2; unsure → P2 |
| 4a | Classifier: what and where | A fine-tuned small multilingual encoder (e.g. multilingual-e5-small or mDeBERTa-v3-small, ~100–300 M parameters; English, German, Hinglish), not an LLM. Runs **on device** in the app as Core ML (iPhone and Mac, same model file). The app sends message + label; the server treats a missing label as P2. I can see and correct the label before sending; corrections become training data |
| 5 | When workflows get built | The bot proposes (repeated request, or anything needing a schedule); nothing runs until I approve it once |
| 6 | App ↔ server | Tailscale (no public port) + WebSocket for chat and live views |
| 7 | Approvals on a locked phone | APNs actionable push with Approve / Deny; the push carries no private text |
| 8 | Server | Oracle A1 on Pay-As-You-Go (€0 within Always Free limits; avoids idle reclaim) |
| 9 | SSH | Dedicated ed25519 key for this server; move to Tailscale SSH once Tailscale is up |
| 10 | Model budget | Not in the app; I set limits outside (e.g. in OpenRouter). A refused request fails the step and notifies me; it never falls back outside the ZDR list |
| 11 | P2 writing (a full LLM reading sensitive inputs and writing prose) | **Deferred**: none of the first PPM workflows reads P2 data. When one does, it runs on my Mac (M5 Pro, 48 GB) via Ollama or MLX over Tailscale when reachable; otherwise a small model on the server, else ask me per decision 3. The iPhone is not used: iOS gives no dependable background time |

## Shape

```text
Own app (iPhone / Mac)                     Server (Oracle A1, Pay-As-You-Go, always on)
  P2 classifier (Core ML, on device)
  chat + label, live view <-- Tailscale + WS -->  ingress (one user: me, tailnet identity)
  approvals        <--- APNs push --------        |
                                                  v
                                              privacy gate  ---- label from the app (missing -> P2)
                                                  |             + rules (regex: emails, IBAN, phone, keys)
                                                  |             + taint from tool outputs
                                                  v
                                              front conversation (the one bot)
                                                  |  "this should be a workflow" -> proposes it
                                                  v
                                              workflow builder (Opus 5.5, OpenRouter, zdr: true)
                                                  |  sees: my intent with private nouns masked,
                                                  |        the tool catalogue, the schema. Never data.
                                                  v
                                              Workflow document --(I approve once)--> compiler/validator
                                                  |
                                                  v
                                              child conversation per workflow
                                                durable timers, tasks, beforeTool approvals
                                                each model step -> model router -> allowed model for its tier
```

## Privacy model

Three tiers. A step's tier is the **highest** of: the classifier's label for my text, the taint of every input it reads, and the tier the workflow document declares. Nothing can lower it.

| Tier | Examples | Models allowed |
|---|---|---|
| P0 public | Kagi results, public datasets, VBB disruptions | any ZDR cloud model (same route as P1; no separate non-ZDR path) |
| P1 personal | my commit messages, private repo names, reminders, trip dates, **anything I type by default** | ZDR cloud models via OpenRouter |
| P2 sensitive | email bodies, anything about my family, health, money, credentials | local model; cloud (ZDR) only with my approval per call |

- **Taint beats classification.** Each tool declares the tier of its output (`gmail.read` → P2, `github.events` on a private repo → P1, `kagi.search` → P0). The classifier only judges free text I type.
- **One question for the classifier.** "Is this P2?" Everything typed is at least P1, so a wrong answer can only fail towards P1-with-ZDR, never towards a retaining provider.
- **Fail closed.** Classifier unsure, or a message arriving without a label → P2.
- **Classifier vs P2 writing.** The classifier reads and never writes: millions of parameters, one label out, runs in milliseconds on device. P2 writing is a full language model that reads sensitive text and writes prose from it (e.g. summarising landlord emails, drafting a reply about a payment); it is large and slow, hence the Mac (decision 11).
- **Decisions survive restarts.** Each label is stored with `memo`, so a resumed step is not re-classified differently.
- **Masking for the builder.** Before a request reaches the builder, proper nouns the gate flags become placeholders (`{repo_1}`, `{person_1}`); the compiler substitutes them back on the server.
- **Audit log.** Every model call records tier, model, provider, ZDR flag and token count in a Document I can view in the app.
- **Residual exposure, accepted.** OpenRouter may keep ZDR traffic for CSAM review and legal holds, and screens all requests for CSAM from 27 Oct 2026.

## Model router

Deterministic code, configured in a Document, not a model call:

| Kind of step | P0 / P1 | P2 |
|---|---|---|
| Build or edit a workflow | Opus 5.5 (`anthropic/claude-opus-5.5`, via Bedrock or Vertex under ZDR) on masked text | same, masked text only |
| Summarise / compose | cheap ZDR model (e.g. on Groq or Together) | Mac model when reachable, else server model; ZDR cloud only after my approval |
| Classify my typed text | on-device encoder in the app | on-device encoder in the app |
| Extract from tool output | cheap ZDR model | Mac model when reachable, else server model |
| Chat with me | cheap ZDR model | Mac model when reachable, else server model; ZDR cloud only after my approval |

- Every OpenRouter request sets `provider.zdr: true`; the router refuses to send one without it.
- Fallback on quota or rate-limit errors: a hook catches the failure, `configure()`s the next model **in the same tier's ZDR list**, retries. Never falls back across tiers or out of ZDR.
- A spending-limit refusal is not retried: the step fails and I get a notification.
- Opus 5.5 is $4 / $20 per million tokens on OpenRouter; builder calls are rare (once per new or changed workflow).
- Opus 5.5 notes for the builder: use structured output (or `tool_choice: auto` with a strict tool), because forced tool choice is rejected on this model; set effort explicitly (default is `medium`).

## Workflow documents

The bot proposes a workflow when a request repeats or needs a schedule; the builder writes it; the compiler validates it before I see it.

```json
{
  "id": "ppm-daily-brief",
  "intent": "Every weekday at 08:00 email me what shipped yesterday and today's reminders",
  "trigger": { "cron": "0 8 * * 1-5", "tz": "Europe/Berlin" },
  "steps": [
    { "id": "events", "tool": "github.events", "args": { "since": "yesterday", "repos": "{my_repos}" } },
    { "id": "reminders", "tool": "reminders.due", "args": { "on": "today" } },
    { "id": "draft", "model": "summarise", "inputs": ["events", "reminders"], "prompt": "Shipped digest, then reminders. Plain text, under 200 words." },
    { "id": "send", "tool": "gmail.send", "args": { "to": "self", "body": "$draft" }, "approval": "first-run" }
  ]
}
```

Compiler rules:
1. Every `tool` must exist in the registry; unknown tools reject the document.
2. Tiers are **computed** from tool taint, not written by the builder (the builder has no `tier` field to set).
3. Any tool that sends, books, posts or deletes needs an `approval` value; `"never"` is allowed only for sends to myself.
4. Each step becomes a durable task; `replay: "safe"` only for read tools.
5. A changed document is a new version; I approve the diff, and running instances finish on the old version.

## Approvals

- Delivered as APNs actionable notifications (Approve / Deny). The push text names the workflow and action only, never the content; details open in the app over Tailscale.
- The APNs call is the one outbound request from the server that is not a model or tool call.
- Needs an Apple Developer account and an APNs key on the server.

## Personal Project Manager: first three workflows, built by the builder

None of these is hand-written. The slice ships only the tools; I ask the bot for each workflow in chat and the builder proposes it. The table is the acceptance target.

| # | Workflow | Tools | Tier | Approval |
|---|---|---|---|---|
| 1 | Reminders from chat ("remind me Thursday to prep the Deepwell pilot") | `reminders.add`, durable timer, push to app | P1 | none (no outside effect) |
| 2 | Daily "shipped" digest of merges and commits | `github.events` | P1 | none (shown in app) |
| 3 | 08:00 weekday email brief (1 + 2 combined) | `gmail.send` to self | P1 | first run only |

None of these needs to *read* Gmail, so P2 data stays out of the first slice.

## Still to measure (not decide)

- How accurately does a fine-tuned small encoder label "P2 or not" on held-out messages of mine? Start simple (embeddings + logistic regression), fine-tune the encoder if that falls short.
- Later, when a workflow first reads P2 data: speed and quality of P2 writing on the Mac, and how often the Mac is unreachable (it sleeps and travels, e.g. the India trip, 17 Feb to 8 Apr).

## Build order (Claude's time, rough)

1. Server skeleton: Pi Durable harness, SQLite, one front conversation, a CLI client instead of the app: about 2 hours.
2. Classifier spike on my Mac: label ~300 of my messages P2 / not, train embeddings + logistic regression, then a fine-tuned encoder if needed, measure on held-out messages, export to Core ML: about 1 hour, plus my 45 minutes labelling.
3. Privacy gate on the server (label check with missing → P2, rules, taint, masking, audit log): about 2 hours.
4. Router with ZDR-only, tier-locked fallback: about 1 hour.
5. Workflow schema, compiler, builder prompt, propose-then-approve flow: about 3 hours.
6. PPM tools (`github.events`, `reminders.*`, `gmail.send`): about 2 hours, plus my time creating the GitHub token and Gmail OAuth client. Then the acceptance run: I ask the bot for workflows 1–3 and approve what the builder proposes (about 30 minutes).
7. App: Tailscale + WebSocket client, on-device classifier with a visible, correctable label, APNs approvals; separate design note: about 30 minutes for the note.

## Mine to do (needs my card, password or account)

1. Oracle sign-up (Frankfurt), upgrade to Pay-As-You-Go, create `VM.Standard.A1.Flex` 2 OCPU / 12 GB, Ubuntu 24.04 aarch64.
2. Generate a dedicated SSH key and add it at VM creation.
3. OpenRouter account and key; turn on ZDR in privacy settings; set a spending limit.
4. Tailscale account; join phone, Mac and server.
5. Apple Developer account and APNs key (when the app starts).
