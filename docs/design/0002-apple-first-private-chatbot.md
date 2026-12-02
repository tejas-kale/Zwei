# 0002: Apple-first private chatbot (v1)

> **Superseded by [0003: Single-chat pivot](0003-single-chat-pivot.md)** on 2026-12-02.

Status: decided, 2026-11-29, after a grilling session. Replaces the server design in 0001; 0001's privacy tiers, taint rule and audit log carry over.

## Why the change

Oracle's free Arm VMs are mostly unavailable, so there is no cloud server for now. Apple now offers Private Cloud Compute (PCC) to third-party apps, and the iPhone and Mac can call every model and API v1 needs directly. The MacBook's only server job in v1 is a bigger local model for sensitive work.

## Decisions

| # | Area | Decision |
|---|---|---|
| 1 | Shape | One SwiftUI multiplatform app (iPhone and Mac) in this repo, iOS 27 / macOS 27 only |
| 2 | v1 scope | A chatbot. No workflows, timers, reminders or workflow builder (v2) |
| 3 | Cloud server | None. Oracle plans from 0001 are parked |
| 4 | Agent loop | My fork of PiDurableKit, in its own GitHub repo, imported as a Swift package pinned to a commit and kept behind Zwei's own interface so it can be swapped |
| 5 | History | CloudKit private database, synced between iPhone and Mac; message text in CloudKit's end-to-end encrypted fields. The kit's SQLite is per-device working state only |
| 6 | Classifier | Apple's on-device model with guided generation answers "is this P2?". A P1/P2 chip by the send button shows the label; I can flip it (lowering P2 → P1 asks first). Every label and flip is saved for training a small encoder later |
| 7 | Tool taint | Gmail content P2; public X posts P0; my X bookmarks and lists P1 |
| 8 | Chat taint | A chat containing any P2 message is P2 for the rest of its life; a banner says so; "new chat" starts clean |
| 9 | P0 / P1 routing | PCC first. OpenRouter (zero data retention enforced on every request) only when PCC fails (quota, context over 32K, error) or when I tap "ask a stronger model". The chat shows which model answered |
| 10 | P2 routing | On-device first, then the Mac's LM Studio server (9–12 B model, reached over Tailscale, skipped if it doesn't answer quickly), then PCC. OpenRouter only after I approve that specific call |
| 11 | Gmail | Read-only (`gmail.readonly`): search, read, summarise. Google Cloud project in Personal mode (my account only, no verification, no 7-day token expiry; can never become a public app) |
| 12 | X | Search recent posts, read a user's posts, my bookmarks and lists, using my existing credits; a cap on posts read per request. No posting |
| 13 | Web search | None in v1. Kagi dropped (its API is billed separately from my subscription) |
| 14 | Summary test | A debug screen summarises the same email on-device and via PCC side by side; I rate each (good / missing detail / wrong); about 30 emails |
| 15 | Carried over from 0001 | Audit log of every model call (tier, model, provider, ZDR flag, tokens; no content). Spending caps set by me outside the app (OpenRouter, X) |

## Routing at a glance

```text
                  P0 / P1                              P2
first            PCC                                  on-device (Apple, ~3B, 8K context)
then             OpenRouter ZDR                       Mac LM Studio over Tailscale (9–12 B)
                 (on PCC failure or my tap)           PCC (32K context, Apple-verified no retention)
never without                                         OpenRouter ZDR, only after I approve the call
my approval
```

## Facts this rests on (checked 2026-11-29)

- PCC for third-party apps: `PrivateCloudComputeLanguageModel`, OS 27 on iPhone and Mac; needs the App Store Small Business Program and a managed entitlement; works in development, TestFlight and ad hoc builds; no API cost, a per-user daily quota; 32K context; tool calling and guided generation supported.
- On-device Foundation Models in OS 27: 8,192-token context on newer devices; tool calling and guided generation; German supported, Hindi not on Apple Intelligence's language list.
- PiDurableKit: has Foundation Models and PCC providers (iOS/macOS 27) and an OpenAI-compatible custom provider (fits OpenRouter and LM Studio). Open issues: #5 (two harnesses on one store), #4 (requests hanging on stalled connections, so every provider call needs a timeout).
- Gmail Personal mode: creator's account only, no verification, no test-user cap, no 7-day refresh-token expiry; iOS and Desktop client types; one-way choice.
- X: pay per post read from credits.

## Mine to do

1. Enrol in the App Store Small Business Program.
2. Request the PCC managed entitlement from Apple.
3. Create a Google Cloud project in Personal mode, enable the Gmail API, create iOS and macOS OAuth clients.
4. Create an X developer app with OAuth 2.0 (PKCE) and a redirect for the app.
5. Create an OpenRouter key; turn on zero data retention; set a spending limit.
6. Install LM Studio (with a 9–12 B model, server on) and Tailscale on the Mac; Tailscale on the iPhone.
7. Fork PiDurableKit to my GitHub.

## Open, for later versions

- v2: workflows, timers and the workflow builder; the Mac as an always-on host for them.
- Fine-tuned small encoder to replace the on-device classifier once enough labels exist.
- Web search provider.
