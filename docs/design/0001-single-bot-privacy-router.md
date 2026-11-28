# 0001: One bot, a privacy gate, a model router and workflows it writes itself

Status: draft, 2026-11-28. Builds on the handoff of the same date (Pi Durable on an always-on server, own app as the channel).

## What changes from the handoff

| Before | Now |
|---|---|
| Eight bots, one conversation each | **One bot** I talk to; each job it takes on runs as a child conversation (a "workflow") under the same harness |
| Model chosen per bot by hand | **Model router** in code picks the model per step from (privacy tier × kind of work) |
| Nothing on privacy | **Privacy gate** labels every step before any model sees it; private steps never leave allowed models |
| Bots' behaviour written by me | **Workflow builder** (Opus 5.5 over OpenRouter) turns a request into a typed workflow document that I approve once |
| First bot: Berlin Advisor (candidate) | First workflows: **Personal Project Manager** |

## Shape

```text
Own app (iPhone / Mac)                     Server (Oracle A1, always on)
  chat, approvals, live view  <------>  ingress (auth, one user: me)
                                            |
                                            v
                                        privacy gate  ---- local classifier (llama.cpp, small model)
                                            |               + rules (regex: emails, IBAN, phone, keys)
                                            |               + taint from tool outputs
                                            v
                                        front conversation (the one bot)
                                            |  "this needs a new workflow"
                                            v
                                        workflow builder (Opus 5.5 via OpenRouter)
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
| P0 public | Kagi results, public datasets, VBB disruptions | any |
| P1 personal | my commit messages, private repo names, reminders, trip dates | decision 1 below: local only, or cloud providers with zero data retention |
| P2 sensitive | email bodies, anything about my family, health, money, credentials | local only |

- **Taint beats classification.** Each tool declares the tier of its output (`gmail.read` → P2, `github.events` on a private repo → P1, `kagi.search` → P0). The classifier only has to judge free text I type, which is the part rules can't know.
- **Fail closed.** Classifier unsure or unavailable → treat as the higher tier.
- **Decisions survive restarts.** Each label is stored with `memo`, so a resumed step is not re-classified differently.
- **Masking for the builder.** Before a request reaches the builder, proper nouns the gate flags become placeholders (`{repo_1}`, `{person_1}`); the compiler substitutes them back on the server.
- **Audit log.** Every model call records tier, model, provider and token count in a Document I can view in the app.

The classifier is the only model-made decision in the gate. Candidate: a small instruct model (1–4 B parameters, quantised) under llama.cpp on the A1. Its output is one label, so speed on 2 Arm cores is fine for classification; whether the same box can also *generate* P1/P2 summaries at a usable speed is unmeasured (spike 2 below).

## Model router

Deterministic code, configured in a Document, not a model call:

| Kind of step | P0 | P1 | P2 |
|---|---|---|---|
| Build or edit a workflow | Opus 5.5 (OpenRouter) | Opus 5.5 on masked text | Opus 5.5 on masked text |
| Summarise / compose | cheap cloud model | per decision 1 | local model |
| Classify / extract | local model | local model | local model |
| Chat with me | cheap cloud model | per decision 1 | local model |

- Fallback on quota or rate-limit errors: a hook catches the failure, `configure()`s the next model **in the same tier's list**, retries. Never falls back across tiers.
- Builder calls are rare (once per new or changed workflow), so Opus cost stays small. Opus 5.5 lists at $4 / $20 per million tokens on Anthropic's own API; OpenRouter's price and model id to be checked.
- Opus 5.5 notes for the builder: use structured output (or `tool_choice: auto` with a strict tool), because forced tool choice is rejected on this model; set effort explicitly (default is `medium`).

## Workflow documents

The builder writes one of these; the compiler validates it before I see it.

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

## Personal Project Manager: first three workflows

| # | Workflow | Tools | Tier | Approval |
|---|---|---|---|---|
| 1 | Reminders from chat ("remind me Thursday to prep the Deepwell pilot") | `reminders.add`, durable timer, push to app | P1 | none (no outside effect) |
| 2 | Daily "shipped" digest of merges and commits | `github.events` | P1 | none (shown in app) |
| 3 | 08:00 weekday email brief (1 + 2 combined) | `gmail.send` to self | P1 | first run only |

None of these needs to *read* Gmail, so P2 data stays out of the first slice.

## Decisions for me

1. **What may P1 data touch?** Local model only (more private, slower, maybe not good enough on 2 Arm cores) or cloud providers with zero data retention (faster, one more party). This decides the hardware question.
2. **Opus via OpenRouter, or Anthropic's API directly?** OpenRouter is one more party in the path; the builder only sees masked text, so the risk is smaller, but it is not zero.
3. **App ↔ server transport and auth** (still open from the handoff).

## Build order (Claude's time, rough)

1. Server skeleton: Pi Durable harness, SQLite, one front conversation, a CLI client instead of the app: about 2 hours.
2. Spike: local model on an Arm VM, classification accuracy on 50 of my own example requests, and generation speed for a 300-word summary: about 1 hour, plus my 20 minutes writing examples.
3. Privacy gate (rules, classifier, taint, audit log): about 3 hours.
4. Router with tier-locked fallback: about 1 hour.
5. Workflow schema, compiler, builder prompt: about 3 hours.
6. PPM tools (`github.events`, `reminders.*`, `gmail.send`) and workflows 1–3: about 3 hours, plus my time creating the GitHub token and Gmail OAuth client.
7. App: separate design note once transport is decided.
