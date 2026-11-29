## Problem Statement

I want a personal AI assistant on my iPhone and Mac that can work with my own data (my Gmail, my X bookmarks and lists) without spreading that data across model providers that keep it. Today's assistants send everything I type to one cloud model, keep it for weeks, and give me no say over which model sees which data.

I also want to know whether Apple's on-device model is good enough to summarise my email. If it is, my most sensitive data never has to leave my phone.

## Solution

Zwei is one chatbot app for iPhone and Mac. It is a single SwiftUI multiplatform app running on iOS 27 and macOS 27, and the two share chat history through my iCloud with message text end-to-end encrypted.

**Labelling.** Before a message is sent, Apple's on-device model labels it P1 (personal) or P2 (sensitive). The label shows as a chip by the send button and I can flip it.

**Tiers from tools.** Data fetched by tools carries its own tier:
- Gmail content is P2.
- Public X posts are P0.
- My X bookmarks and lists are P1.

Once a chat contains P2, it stays P2.

**Routing.** A deterministic router picks the model:
- **P0 and P1:** Private Cloud Compute (PCC) first. OpenRouter with zero data retention is used when PCC fails or when I tap "ask a stronger model".
- **P2:** on-device first, then a 9–12B model in LM Studio on my Mac (reached over Tailscale), then PCC. OpenRouter only after I approve that specific call.

Every model call goes into an audit log.

**Tools in v1:**
- Gmail, read-only: search, read, summarise.
- X, read-only: search recent posts, read a user's posts, my bookmarks and lists. There is a cap on posts read per request.

A debug screen compares on-device and PCC summaries of the same email so that I can rate them.

## User Stories

### Chatting

1. As the owner, I want one chat app on both my iPhone and my Mac, so that I can use Zwei wherever I am.
2. As the owner, I want to start a new chat, so that I can begin a fresh topic.
3. As the owner, I want to see a list of my chats, newest first, with a title for each, so that I can find an earlier conversation.
4. As the owner, I want a chat I start on the iPhone to appear on the Mac, and the other way round, so that I can continue anywhere.
5. As the owner, I want replies to stream in as they are written, so that I am not left waiting for a long answer.
6. As the owner, I want each reply to show which model wrote it (on-device, Mac, PCC or OpenRouter, plus the model name), so that I always know where my words went.
7. As the owner, I want to delete a chat on one device and have it disappear on the other, so that deletion means deletion.
8. As the owner, I want to rename a chat, so that my chat list stays readable.
9. As the owner, I want the app to keep working offline for chats it can answer on-device, so that sensitive work doesn't depend on the network.
10. As the owner, I want a clear message when no allowed model is reachable, so that I know why a reply didn't come.
11. As the owner, I want to stop a reply that is still being written, so that I don't waste quota on a wrong turn.
12. As the owner, I want to retry a failed reply, so that a transient error doesn't cost me the question.

### Privacy labels

13. As the owner, I want each message labelled P1 or P2 by Apple's on-device model before it is sent, so that the router knows how private my words are.
14. As the owner, I want to see the label as a chip next to the send button while I type, so that I know how a message will be treated.
15. As the owner, I want to tap the chip to raise P1 to P2 without any prompt, so that I can always make something more private.
16. As the owner, I want lowering P2 to P1 to ask "are you sure?", so that I don't leak by a mistaken tap.
17. As the owner, I want every label and every flip saved with the message text on my devices, so that I can later train a better classifier on my own examples.
18. As the owner, I want a message to count as P2 when the classifier fails, times out or is unsure, so that errors fail closed.
19. As the owner, I want rules to force P2 whatever the classifier says when a message contains an email address, IBAN, phone number or something that looks like an API key, so that obvious secrets are caught.
20. As the owner, I want classification to take well under a second, so that labelling doesn't slow down chatting.

### Chat taint

21. As the owner, I want a chat that contains any P2 message or P2 tool result to stay P2 for every later turn, so that sensitive context never reaches a less private model.
22. As the owner, I want a banner on a P2 chat that says so, so that I understand why it is answered by on-device or private models.
23. As the owner, I want "new chat" to start clean at P1, so that I can get back to stronger models easily.
24. As the owner, I want nothing in the app able to lower a chat's tier, so that a bug can't undo taint.

### Routing: P0 and P1

25. As the owner, I want P0 and P1 messages answered by Private Cloud Compute first, so that even ordinary chat uses Apple's no-retention cloud.
26. As the owner, I want Zwei to fall back to OpenRouter when PCC fails because my quota is used up, the context is over 32K tokens, or it returns an error, so that I still get an answer.
27. As the owner, I want an "ask a stronger model" action on any P0 or P1 answer, so that I can choose OpenRouter when PCC's answer isn't good enough.
28. As the owner, I want every OpenRouter request to require zero data retention, and the router to refuse to send one that doesn't, so that no OpenRouter provider keeps my data.
29. As the owner, I want to choose which OpenRouter model "stronger" means in settings, so that I can change models without an update.
30. As the owner, I want rate-limit errors on OpenRouter to try the next model on my list, never anything outside zero retention, so that resilience never costs privacy.
31. As the owner, I want a spending-limit refusal from OpenRouter to show as an error, not be retried, so that limits I set outside the app hold.

### Routing: P2

32. As the owner, I want P2 messages answered on-device first, so that my most sensitive data stays on the phone or Mac I'm using.
33. As the owner, I want a P2 task that is too big for on-device (over 8K tokens of context, or a failure) to go to the LM Studio model on my Mac when it's reachable over Tailscale, so that bigger sensitive jobs still stay on my hardware.
34. As the owner, I want the Mac skipped if it doesn't answer within a few seconds, so that a sleeping Mac doesn't stall my phone.
35. As the owner, I want PCC used for P2 after the Mac, so that big sensitive jobs still go somewhere with verified no retention.
36. As the owner, I want a P2 request to reach OpenRouter only after I approve that specific call, after seeing exactly what would be sent, so that I decide each case.
37. As the owner, I want a denied OpenRouter request for P2 to end with a clear message, so that I know why there's no answer.
38. As the owner, I want the Mac's LM Studio address and model chosen in settings, so that I can change the model without an update.

### Gmail

39. As the owner, I want to connect my Gmail account once in the app's settings, so that Zwei can read my mail.
40. As the owner, I want the connection to keep working without re-signing in every week, so that it doesn't nag me.
41. As the owner, I want Gmail access to be read-only, so that Zwei can never send, change or delete my mail.
42. As the owner, I want to ask "what did my landlord send last week?" and have Zwei search my mail and answer, so that I don't dig through my inbox.
43. As the owner, I want to ask for a summary of a specific email or thread, so that I get the gist quickly.
44. As the owner, I want anything read from Gmail to taint the chat as P2, so that email content only reaches allowed models.
45. As the owner, I want answers that use email to say which emails they used (sender, subject, date), so that I can check the source.
46. As the owner, I want to disconnect Gmail and have its tokens removed, so that I can revoke access cleanly.
47. As the owner, I want Gmail tokens kept in the Keychain, synced through iCloud Keychain, so that both devices are connected and the tokens never sit in the chat store.

### X

48. As the owner, I want to connect my X account once, so that Zwei can read my bookmarks and lists.
49. As the owner, I want to ask Zwei to search recent posts on a topic, so that I can follow a discussion without the X app.
50. As the owner, I want to ask for a user's recent posts, so that I can catch up on someone.
51. As the owner, I want to ask about my bookmarks and lists, so that I can find things I saved.
52. As the owner, I want public posts treated as P0 and my bookmarks and lists as P1, so that each is routed correctly.
53. As the owner, I want a cap on how many posts one request may read, adjustable in settings, so that one careless question can't spend my credits.
54. As the owner, I want answers that use X to link to the posts they used, so that I can read the originals.
55. As the owner, I want Zwei unable to post, reply or like, so that it can't act on X in my name.
56. As the owner, I want to disconnect X and have its tokens removed, so that I can revoke access cleanly.

### Mac as model host

57. As the owner, I want the iPhone to reach the LM Studio model on my Mac only over Tailscale, so that the model isn't exposed on any network.
58. As the owner, I want the app to show whether the Mac model is reachable right now, so that I know where P2 work will go.
59. As the owner, I want the Mac app to use the same LM Studio model locally when I'm on the Mac, so that both devices behave alike.

### Approvals

60. As the owner, I want an approval card in the chat when a P2 request would go to OpenRouter, showing the model, the provider and the exact text, so that I can approve or deny on the spot.
61. As the owner, I want each approval to cover only that one call, so that approving once never becomes a standing permission.

### Audit log

62. As the owner, I want every model call recorded with time, tier, kind (classify, chat, summarise), model, provider, zero-retention flag and token counts, with no content, so that I can check what saw what.
63. As the owner, I want to read the audit log in the app, filtered by tier and provider, so that I can review it easily.
64. As the owner, I want classifier calls in the audit log too, so that I see every model call, not only replies.

### Summary test

65. As the owner, I want a debug screen that lists my recent emails, so that I can pick ones to test.
66. As the owner, I want the screen to summarise the chosen email with the on-device model and with PCC side by side, so that I can compare them directly.
67. As the owner, I want to rate each summary as good, missing detail or wrong, with an optional note, so that I build up a judgement.
68. As the owner, I want a running tally per model (good / missing detail / wrong, and how long each took), so that after about 30 emails I know whether on-device is good enough.
69. As the owner, I want emails too long for the on-device context shown as such, not silently cut, so that the comparison is fair.
70. As the owner, I want the comparison never to use OpenRouter, so that testing doesn't leak email.
71. As the owner, I want to export the ratings (no email content) as a file, so that I can analyse them.

### Settings and setup

72. As the owner, I want one settings screen for connections (Gmail, X), model choices (OpenRouter list, LM Studio address and model), the X read cap and the audit log, so that configuration is in one place.
73. As the owner, I want API keys (OpenRouter, X) and tokens stored only in the Keychain, so that they never appear in the chat store, logs or audit log.
74. As the owner, I want the app to show what's missing (no PCC entitlement, no Mac, no OpenRouter key) and what routing falls back to without it, so that a partly set-up app still works predictably.

## Implementation Decisions

- **One app, two platforms.** One SwiftUI multiplatform target for iOS 27 and macOS 27. All behaviour lives in a UI-free core module that both platforms' views drive.
- **Chat engine (the core's public interface).**
  - It is the one entry point: start or open a chat, send a message with a label, stop, retry, approve or deny a pending call, and ask a stronger model.
  - It emits a stream of events: reply text chunks, the model and provider used, the chat's tier, tool calls made, approval requests, errors.
  - Views only render events and send intents.
- **Agent loop.**
  - My PiDurableKit fork is a separate GitHub repo, added as a Swift package pinned to a commit.
  - The engine wraps it behind Zwei's own interface: nothing outside the engine imports the kit.
  - Every model provider is a kit provider: the kit's own on-device and PCC providers, and its OpenAI-compatible custom provider for LM Studio and OpenRouter.
  - The kit's SQLite store is per-device working state, one harness per store, never shared between devices, because of kit issue 5.
  - Every provider call has a timeout, because of kit issue 4.
- **Classifier.**
  - An on-device Foundation Models session with guided generation returns a typed result of P1 or P2, with a confidence.
  - Low confidence, a timeout or an error gives P2.
  - Regex rules for emails, IBANs, phone numbers and key-like strings force P2.
  - Labels and user flips are stored locally as training examples.
- **Tiers.**
  - P0 public, P1 personal, P2 sensitive. A message's tier is the highest of its label, the rule hits and the taint of any tool results in context.
  - A chat's tier only rises, and it is stored with the chat and synced.
  - Tools declare their output tier: Gmail tools P2, X public search and user posts P0, X bookmarks and lists P1.
- **Router.** A pure function from (chat tier, failure so far, user action) to the next provider or an approval request:
  - P0/P1: PCC, then OpenRouter (my ordered list) on PCC failure (quota, context over 32K, error) or on "ask a stronger model".
  - P2: on-device, then the Mac's LM Studio if reachable within a short timeout, then PCC, then OpenRouter only behind a per-call approval.
  - OpenRouter requests always carry zero data retention as required, and the router refuses to send one without it.
  - Rate limits move down the same list; spending-limit refusals are terminal.
- **History.**
  - The CloudKit private database is the source of truth for chats shown in both apps.
  - Message text, titles and tool results go in CloudKit encrypted fields, so they are end-to-end encrypted whether or not Advanced Data Protection is on.
  - Metadata (timestamps, tier, model used) may be plain.
  - CloudKit records are handled directly rather than through automatic SwiftData sync.
- **Tools.**
  - Gmail: search messages, read a message or thread, using the `gmail.readonly` scope only. OAuth through Google Sign-In with PKCE, against a Google Cloud project in Personal mode.
  - X: recent search, a user's posts, my bookmarks, my lists' posts, using OAuth 2.0 with PKCE, read scopes only. Every X call is capped by a posts-read budget per request.
- **Secrets.** Keychain items synchronised by iCloud Keychain for the OpenRouter key, Gmail tokens and X tokens. Never in CloudKit records, the kit store, logs or the audit log.
- **Audit log.** Local and synced, with one record per model call: time, tier, kind, model, provider, zero-retention flag, tokens in and out. No content.
- **Summary test.** A debug-only screen backed by an engine call that summarises one email on a named provider (on-device or PCC only). Ratings and timings are stored locally and exportable without content.
- **Mac model host.** LM Studio's server runs on the Mac, and the apps reach it only at the Mac's Tailscale address. Reachability is checked with a short timeout before routing.

## Testing Decisions

- **A good test drives the chat engine as the apps do.** It sends messages with labels, approves or denies, and asks for a stronger model. It asserts only on what comes out:
  - the emitted events;
  - which fake provider received which request, with its tier and zero-retention flag;
  - which fake tool calls happened;
  - what was written to the fake store and audit log.

  Tests never assert on the kit's internals or the engine's private types.
- **One seam: the chat engine API.** Behind it:
  - fake providers for on-device, PCC, LM Studio and OpenRouter plug into the kit's custom-provider hook, so the real PiDurableKit loop runs. Each can be scripted to answer, fail with quota, overflow its context, time out or refuse for spending;
  - a fake classifier (scripted labels and failures);
  - fake Gmail and X clients (fixtures, and a count of posts read);
  - a fake CloudKit store (which also records which fields were written encrypted);
  - a fake Mac reachability.
- **What the seam covers:**
  - classifier outcomes and fail-closed behaviour;
  - rule-forced P2;
  - chat taint only rising;
  - P0/P1 routing and escalation;
  - P2 routing (on-device, then Mac, then PCC), with OpenRouter behind approval;
  - zero retention always set;
  - the X read cap;
  - tool taint;
  - the audit log's contents (no content fields);
  - encrypted fields for message text;
  - the summary comparison never touching OpenRouter.
- **SwiftUI views** get a few manual or simulator smoke checks only: the label chip, the approval card, the P2 banner and the summary-compare screen.
- **Prior art:** none in this repository yet. The PiDurableKit crash spike in my experiments repository is the model for tests that reopen a store.

## Out of Scope

- Workflows, timers, reminders, the workflow builder and any always-on server (v2).
- The Oracle VM and the server design in design note 0001.
- Web search (Kagi dropped; no provider in v1).
- Sending, drafting, modifying or deleting email; posting, replying or liking on X.
- A fine-tuned encoder classifier (later, from the labels v1 collects).
- Push notifications.
- App Store release (TestFlight or development builds only).
- Hindi-language handling beyond what the on-device model happens to do.

## Further Notes

- Design record: `docs/design/0002-apple-first-private-chatbot.md` (decisions 1–15). It replaces 0001's server design; 0001's tiers, taint rule and audit log carry over.
- My setup steps (they need my accounts):
  1. Enrol in the App Store Small Business Program.
  2. Request the PCC entitlement.
  3. Create a Google Cloud project in Personal mode, with iOS and macOS OAuth clients.
  4. Create an X developer app with OAuth 2.0.
  5. Get an OpenRouter key, with zero retention on and a spending limit set.
  6. Install LM Studio and Tailscale on the Mac, and Tailscale on the iPhone.
  7. Fork PiDurableKit.
- Until the PCC entitlement arrives, routing must still work: P0/P1 go to OpenRouter, and P2 goes to on-device, then the Mac, then approval-gated OpenRouter (story 74).
- On-device context is 8,192 tokens on OS 27, and PCC's is 32K. Many email threads will exceed on-device context; the summary test will show how often.

