# 0003: Single-chat pivot

Status: decided, 2026-12-02, from the 21 tickets on [Map: Zwei single-chat pivot][map]. Supersedes 0001 and 0002. Terms are as defined in `GLOSSARY.md`.

## In one paragraph

Zwei becomes one never-ending **Chat** on iPhone and Mac. Every Turn goes to Gemini on a paid AI Studio key, on one of three **Brains** chosen by **Routing**. Zwei keeps a long-term memory it writes itself: **Source** is the Chat's append-only record, and the **Writer** distils it into **Topic notes** and **Core**, which you can view, edit and **Forget** on a memory screen. Gmail, Google Calendar, GitHub and X are connected: reads are free, and every **Write** needs your permission. **Workflows** run on a **Schedule** or a **Watch**, fired by the Mac menu-bar app, and end in at most one **Post**. **Activity** records every **Call**, and **Spend** is estimated against your **Budget**. Privacy tiers, the classifier, taint, PCC, local models, OpenRouter and separate chats are gone. (Note: spec #92, Private Brain, partly reverses the removal of local models by adding a fourth, on-device Brain chosen via a per-device Private toggle.)

## Carried over from v1

These two decisions from 0002 still hold:

1. **Agent loop:** the user's PiDurableKit fork, imported as a Swift package pinned to a commit, kept behind Zwei's own interface so it can be swapped. Only `ZweiEngine` imports it. Its SQLite tables are per-device scratch ([How is Source stored and synced?][39]; ADR 0002).
2. **Storage and sync:** the CloudKit private database (container `iCloud.com.tejaskale.zwei`), with content in end-to-end encrypted fields. What changes is the shape: one record per Source entry through `CKSyncEngine`, not one chat per record set.

## 1. Chat and Source

1. **One Chat, no others.** v1's separate chats are deleted, not imported ([Which existing code does the pivot remove, keep or rewrite?][46]).
2. **Source is the Chat.** It holds your messages and Reactions, Zwei's replies, Posts, tool results and your hand edits to Topic notes. The Chat is a view of it ([What are memory's parts in Zwei's domain?][29]).
3. **Local store:** one Zwei SQLite file per device holds Source's tables with FTS5 beside them, and a full copy of Source, forever. PiDurableKit's tables sit in the same file under a prefix and never sync ([How is Source stored and synced?][39]).
4. **An entry carries** a UUID (also its CloudKit record name), its kind, the time written (device clock, clamped to never land before the newest entry that device has seen), the device that wrote it, and a target for entries that point back at another ([How is Source stored and synced?][39]).
5. **Order:** by time written, device as tie-break. A Turn's replies always follow its message; late-syncing entries slot into place ([How is Source stored and synced?][39]).
6. **Append-only:** Reactions, Confirm and Cancel, revised Proposals and hand edits are new entries pointing at their target, folded onto it in the Chat. Redaction is the only rewrite. A sent message can't be edited: Forget it or send a correction ([How is Source stored and synced?][39]).
7. **Sync:** `CKSyncEngine`, state persisted, one encrypted record per entry in a new zone. A reply stays on the device while it streams and is written and synced when its Turn ends (completed, stopped or failed). Both devices may run Turns at once; neither sees the other's reply until it lands ([How is Source stored and synced?][39]).
8. **Items:** a tool call makes one Source entry per **Item** (email, event, PR), each pointing at the tool call. The entry holds details, a preview and the service reference. Full text is stored once per Item version and shared, searchable, cut at ~256 KB with a marker, synced as a CloudKit asset when large, and never aged. Attachments are kept as name, type, size and reference only ([How much of a large tool result does Source keep?][40]).

## 2. Memory

1. **Parts:** the **Topic note** is the unit of memory: Markdown, written by the Writer, every claim citing Source entries. **Core** is the one size-limited Topic note always in context (2,000 characters in the prototype); otherwise it is edited and forgotten like any other ([What are memory's parts in Zwei's domain?][29]).
2. **Derived views:** Recent, Timeline and Links are rebuilt by code from notes and Source; neither the Writer nor you write them ([What are memory's parts in Zwei's domain?][29]).
3. **Reader:** each Turn starts from Core, Recent and the list of Topic notes, and recalls more with tools: FTS5 (BM25) search over Source, a regex tool (GrepMem style), reading notes and following Links. Embeddings are deferred; if added, only for notes and Core, never synced ([Research: local search and CloudKit storage for memory][28]).
4. **Writer, when:** after ~10 minutes of quiet or ~20 new Source entries, whichever comes first, and always just before compaction ([When and where does the memory Writer run?][30]).
5. **Writer, where:** whichever device is open, holding a CloudKit lease record `{ holder, expiresAt, cursor }` taken with save-if-unchanged, 5 minutes long, renewed every minute. The cursor is the last Source entry processed, so a run that dies loses nothing. On leaving the app the iPhone schedules a `BGProcessingTask` (not before 10 minutes); otherwise the next device to open runs it ([When and where does the memory Writer run?][30]).
6. **Writer, how:** always Hydrogen, not routed. Input is Source since the cursor, Core and the list of notes; it opens the notes it revises with tools. A hand edit or Forget wins: the Writer's `.ifServerRecordUnchanged` save fails, so it re-reads and revises on top, and any line citing a redacted entry is dropped at save ([When and where does the memory Writer run?][30]).
7. **Writer, visibility:** silent in the Chat. On failure (429, quota, network) the cursor doesn't move and the next trigger retries; after 3 failures in a row the memory screen shows "Memory last updated …, failing: <reason>" ([When and where does the memory Writer run?][30]).
8. **Storage:** one small encrypted CloudKit record per Topic note and one for Core, saved with `.ifServerRecordUnchanged` and merged on `serverRecordChanged` ([Research: local search and CloudKit storage for memory][28]).
9. **Hand edits:** each saved edit becomes a Source entry ("Your edit"), and the edited line's citations are **replaced** by that entry (shown as ✎). Forgetting the original message no longer removes the edited line; forgetting the line redacts your edit. *Settled in this spec.*
10. **Forget** starts from a Topic note, a line, a Source entry in the memory screen's sources pane, or any entry in the Chat (§8). It redacts the whole Source entries involved and removes every line in any note or Core that rests on them. Forgetting an Item wipes every version of its text. A preview always lists every redaction and every line removed, grouped by note, warning when other notes are affected; it can't be undone. A note left empty disappears; Core stays. Each device then deletes its kit conversation rows and rebuilds from the redacted Source ([What are memory's parts in Zwei's domain?][29]; [Prototype: the memory screen][36]; [How much of a large tool result does Source keep?][40]; ADR 0001).
11. **Redaction** leaves a dated "Forgotten on …" marker in the Chat, locally and in CloudKit ([What are memory's parts in Zwei's domain?][29]).

## 3. Turns and Brains

1. **Brains:** Lite (`gemini-3.5-flash-lite`), Hydrogen (`gemini-4-hydrogen`) and Neon (`gemini-4-neon`). 3.8 Flash is dropped (superseded by Hydrogen, same price from 1 Jan 2027), and no 3.8 Flash-Lite text model exists ([Research: Gemini models and Decision-1 on AI Studio][25]; [How do Decision-1 routing and the per-message override work?][31]).
2. **Routing:** a Decision-1 `choice` question over the three Brains (`POST /v1beta/decisions`), given your message plus the last ~8 Source entries; Core is not sent. If Decision-1 fails, the Turn runs on Hydrogen ([How do Decision-1 routing and the per-message override work?][31]).
3. **One Brain per Turn:** it runs everything from your message to the final reply, memory searches and connector calls included. This avoids Gemini's thought-signature 400s ([Research: Gemini as a PiDurableKit provider][26]; [How do Decision-1 routing and the per-message override work?][31]).
4. **Force:** a chip by the send button reading "Auto ▾" picks a Brain for the next message only and resets after send. A forced Turn never falls back ([How do Decision-1 routing and the per-message override work?][31]).
5. **Step-up:** a failure before any output or tool call retries once, then steps up (Lite → Hydrogen → Neon; Neon → Hydrogen). After a tool call it retries the same Brain once, then shows an error with Retry. Gemini 429 and quota errors get their own classifier ([How do Decision-1 routing and the per-message override work?][31]).
6. **Clients:** chat through PiDurableKit's built-in Gemini adapter, registered as a `CustomProvider` with explicit model entries and `builtinProviders: false`. Decision-1 through a small hand-written `URLSession` client. The key lives in the Keychain. The paid tier does not train on prompts ([Research: Gemini as a PiDurableKit provider][26]; [Research: Gemini models and Decision-1 on AI Studio][25]).
7. **Working context:** fixed system text and tools first, then a history that only grows, so Gemini's implicit-cache prefix stays stable. Thinking is medium on every Brain, fixed ([What does each Turn's working context hold, and when does it compact?][41]).
8. **Memory in context:** after each Writer run, one "memory updated" entry is appended, holding Recent and the notes list (title plus one line, most recently changed first). A setting, "Memory in prompt", places Core either in that entry (B, default, keeps the cache) or in the system text (A, loses the cache after each Writer run). Each Turn records its placement, cached tokens and estimated cost so you can compare ([What does each Turn's working context hold, and when does it compact?][41]).
9. **Compaction:** while the cache is warm the context may grow to ~128K tokens. It is cold if the Brain differs from the last request's, ~60 minutes have passed (a setting), or the last response reported almost no cached tokens; a cold Turn compacts before sending. Every compaction keeps the newest ~16K tokens word for word and drops only what the Writer's cursor has passed. The summary is written by code in `beforeCompact`: the dropped date range and the notes those entries fed, with the latest "memory updated" entry re-appended ([What does each Turn's working context hold, and when does it compact?][41]).
10. **Items in context:** tools return details, preview and id; `read_item(id, page)` returns full text in ~8K-token pages ([What does each Turn's working context hold, and when does it compact?][41]).

## 4. Connectors and Writes

1. **Connectors:** Gmail, Google Calendar, GitHub and X. Clients, OAuth and keychain stores are kept from v1 ([Which existing code does the pivot remove, keep or rewrite?][46]).
2. **Google Calendar** uses the Google Calendar API, not EventKit: the Gmail connector's Personal-mode Cloud project gains the `calendar.events` scope (the hard-coded Gmail scope list is parameterised, with a one-off re-consent), polled with `syncToken` since Zwei has no server ([Research: Calendar access on iOS and macOS][27]).
3. **Write:** any change at a service, quiet tidy-ups included (mark read, labels, archive, X bookmarks). Reads are free. No "always allow". Every Write tool is new ([How do connector writes get confirmed?][32]).
4. **Permission by message:** a message that names the action and its targets and leaves nothing material to guess runs at once, through the kit's `beforeTool` hook. Bulk is fine when asked for ([How do connector writes get confirmed?][32]).
5. **Proposal:** otherwise the Turn ends with one card holding all its Writes, all or nothing, showing exactly what will happen. Confirm or Cancel; reply to revise, which replaces it; a reply that plainly accepts the latest open Proposal confirms it. No expiry, but Confirm re-reads the target and makes a fresh Proposal if it changed. Proposals are Source entries, not paused tool calls ([How do connector writes get confirmed?][32]).
6. **Either device:** the first to Confirm claims the Proposal through CloudKit and does the Writes; the other shows them done ([How do connector writes get confirmed?][32]).
7. **Afterwards:** a short result entry with a link ("Sent to Anna"). Undo for a few minutes where the service allows (read state, labels, calendar moves), never for sent mail or public posts. A partial failure shows which Writes succeeded, with Retry for the rest ([How do connector writes get confirmed?][32]).

## 5. Workflows, Watches and Runs

1. **Workflow:** a prompt, either a Schedule or a Watch (never both), and the connectors it may use. Every Post comes from a Workflow, except Zwei's notices about itself ([What is a workflow in the single chat?][33]; [Are event-triggered Workflows part of the pivot?][44]; [What caps keep Gemini spending in check?][42]).
2. **Managing:** you ask in the Chat; Zwei drafts the Workflow and asks you to confirm it. A Workflows screen lists them with pause, edit, delete and recent Runs ([What is a workflow in the single chat?][33]).
3. **Run context:** a fresh, throwaway context capped at ~64K: Core at the top, the prompt, unacknowledged earlier Posts and, for a Watch, the batch of matched Items. It may search Source and open notes. No compaction; hitting the cap fails the Run ([What is a workflow in the single chat?][33]; [What does each Turn's working context hold, and when does it compact?][41]).
4. **Run Brain:** Decision-1 chooses between Lite and Hydrogen only; Neon only when the Workflow pins it ([How do Decision-1 routing and the per-message override work?][31]).
5. **Output:** at most one Post, with the Run's tool results in Source attached to it; a quiet Run may end with none. A Run never writes: it may end its Post with a Proposal, and confirming it acknowledges the Post ([What is a workflow in the single chat?][33]).
6. **Acknowledge:** react with any emoji, or send a related message straight after (the model judges). The next Run folds every unacknowledged earlier Post into one; those become Superseded ([What is a workflow in the single chat?][33]).
7. **Where Runs execute:** the Mac app registers as a login item (`SMAppService.mainApp`) when the first Workflow is made, stays in the menu bar with its window closed, and runs Runs in-process on one harness and store (avoiding kit issue #5). Settings shows its status; it unregisters when no Workflows are left ([Where do scheduled runs execute?][34]).
8. **Sleep:** Runs due during sleep happen at the next wake, and the Post says it was late. An optional "Wake Mac for Workflows" guide shows the `pmset repeat` command for two minutes before your earliest daily Run and flags when it no longer matches ([Where do scheduled runs execute?][34]).
9. **Claim:** each Workflow has its own CloudKit record `{ due time, holder, expiresAt, attempts, nextRetryAt }`, separate from the Writer's lease, held for 5 minutes and renewed each minute. A Run that dies leaves no Post and is redone from scratch. Retries back off for about an hour, any device may take one, and the last to fail posts the failure notice ([Where do scheduled runs execute?][34]).
10. **No duplicates:** a scheduled Post's record ID derives from (Workflow, due time); a Watch Post's from (Workflow, batch) ([Where do scheduled runs execute?][34]; [Are event-triggered Workflows part of the pivot?][44]).
11. **Missed times:** one late Run covers everything since the last ([What is a workflow in the single chat?][33]).
12. **iPhone:** a `BGProcessingTask` needing the network, "not before" the next due time, sharing the Writer's setup; otherwise overdue Runs run when you open the app ([Where do scheduled runs execute?][34]).
13. **Watch:** the Mac polls every 5 minutes while awake from cursors the connectors already keep (Gmail history, Calendar `syncToken`, GitHub notifications with `Last-Modified`), and catches up after sleep. Matching uses the service's own filter, applied by code at no Gemini cost. All matches from one poll go into one Run; Items count as handled only when the Run finishes, with cursor and handled versions under the Workflow's claim. A new Item version fires again. Gmail, Calendar and GitHub only: X charges per read. The iPhone doesn't poll in the background; on open it checks once if the Mac hasn't polled lately ([Are event-triggered Workflows part of the pivot?][44]).
14. **Watch filter, shown and edited:** the Workflow shows a plain sentence ("Emails from Anna to me") above the service's own filter (`from:anna to:me`). You change it by asking in the Chat, where Zwei redrafts it for you to confirm, or by editing the raw filter on the Workflows screen. Both show the last few matching Items before you save. *Settled in this spec.*

## 6. Notifications

1. **What alerts:** every Post (Run Posts, Proposals made by a Run, failed Runs, Zwei's notices about itself). Nothing from a Turn you are in ([How do Posts and Proposals notify on iPhone and Mac?][43]).
2. **Where:** the writing device shows a local notification; the Mac also alerts when a Post syncs in; the iPhone alerts through a visible `CKQuerySubscription` on Posts, separate from `CKSyncEngine`'s own silent subscription ([How do Posts and Proposals notify on iPhone and Mac?][43]; [Research: CloudKit subscriptions as a push channel][38]).
3. **No double Alerts:** the writing device sets an unencrypted flag on the Post that the subscription filters on. If the Mac was used in the last ~2 minutes, only the Mac alerts. No banner while Zwei is in front. Acknowledging on one device clears the other's Alert on sync ([How do Posts and Proposals notify on iPhone and Mac?][43]).
4. **Text:** from an unencrypted Workflow-name field ("Morning brief posted", "Morning brief: Proposal waiting", "Morning brief: Run failed"; "Zwei" for notices). A Notification Service Extension tries to fetch and decrypt the Post and show its first line ([How do Posts and Proposals notify on iPhone and Mac?][43]).
5. **Actions:** tapping only opens Zwei at the Post. Badge (iPhone icon and Mac menu-bar icon) shows the "Needs you" count, set locally. Quiet hours come from Focus; Alerts are normal priority ([How do Posts and Proposals notify on iPhone and Mac?][43]).

## 7. Spend and Activity

1. **No caps of Zwei's own.** The AI Studio monthly project spend cap, backed by the $250 Tier 1 cap, is the only hard stop. Zwei never pauses, steps down or refuses work for spending ([Research: Gemini spend and rate limits on AI Studio][37]; [What caps keep Gemini spending in check?][42]).
2. **Budget:** one monthly figure you enter to match the AI Studio cap. One Post at 80% ([What caps keep Gemini spending in check?][42]).
3. **Spend:** estimated from each Call's tokens × list prices. Each screen labels its Spend values as estimates once;
   individual amounts use plain currency, without repeated "est." prefixes (user refinement, 2026-12-02).
   No API reports cost to an API key ([Research: Gemini spend and rate limits on AI Studio][37]).
4. **When AI Studio stops calls** (402, or a 429 that won't clear): your message fails with Retry and one Post goes to "Needs you"; Runs due meanwhile are marked missed, not caught up; the Writer catches up later. The $10-per-10-minutes spend-rate 429 is handled by backoff, unseen ([What caps keep Gemini spending in check?][42]).
5. **Activity:** one Call per Gemini and connector call, Watch polls included, with no content: Brain or service and operation, the Turn, Run or Watch, tokens or quota cost, estimated cost, latency, outcome. Synced by `CKSyncEngine` in encrypted fields; Calls kept 90 days, monthly per-Brain totals forever. Forget leaves it alone ([What replaces the audit log?][45]).
6. **Where you see it:** a Spend page in Settings (the month against the Budget, split by Chat, Workflows, Writer and Routing, and by Brain), with an Activity list under it filterable by Brain, connector, Workflow and failures. A reply's Brain pop-up shows that Turn's tokens and cost and "show calls"; so does a Run's Post ([What caps keep Gemini spending in check?][42]; [What replaces the audit log?][45]).

## 8. UI on iPhone and Mac

**Navigation refinement, decided by the user on 2026-12-02:** Chat is the main screen, with Settings at the top
left on iPhone and Mac and no bottom tab bar. Memory (the Library) is a group inside Settings; "Show in Memory"
from a Chat entry still opens it directly. Returning from a source to the Chat, or opening a Post from an Alert,
returns to Chat. This supersedes the earlier three-tab navigation from [the code survey][46].

### Chat

1. **One stream** with day separators; no paging by day, no scrubber. Opens on the newest ~100 entries and loads older pages as you scroll up ([Prototype: the single-chat timeline on iPhone and Mac][35]; [How is Source stored and synced?][39]).
2. **Cards:** tool results as rich cards above the reply (emails, events, PRs, notes read), one card per tool call with a preview per Item that expands to full text. Posts carry an accent rule; a failed Run a red one. A Proposal is a card with Confirm, Cancel and "reply to revise", then Undo ([Prototype: the single-chat timeline on iPhone and Mac][35]; [How much of a large tool result does Source keep?][40]).
3. **Action row under each bubble** *(settled in this spec, replacing the prototype's left column)*: under messages, replies and Posts, a row of icons: React, Copy, Show in Library, Forget…, and on Zwei's replies the Brain dot. It is always shown under the newest reply and under unacknowledged Posts; on older entries it appears when you tap (iPhone) or hover (Mac) the bubble. Forget… opens the same preview as in the Library.
4. **Brain dot:** a coloured dot on both devices, never on your messages. Tapping or clicking opens a pop-up: Brain, "forced" or "↑ from Lite", time, tokens, cached tokens, estimated cost, Core placement and "show calls". *Settled in this spec, replacing the Mac's named tag.*
5. **Times:** on the Mac, the row starts with the entry's time, at its left. On the iPhone, dragging the stream left reveals every entry's time in the margin, as in Messages; release to hide. *Settled in this spec.*
6. **"Needs you" tray** above the composer: open Proposals, unacknowledged Posts and failed Runs; tapping jumps to the entry. On iPhone it shrinks to an "N need you" pill ([Prototype: the single-chat timeline on iPhone and Mac][35]).
7. **Palette:** "Search or go to date ⌘K" in the Mac title bar; 🔍 in the iPhone header. It takes free words (FTS5 over Source), a date in plain words ("14 sep", "yesterday", "last friday", going to the nearest day with entries), `brain:lite|hydrogen|neon` and `from:"Workflow name"`. Terms combine with AND, and the palette suggests as you type. Enter jumps to the result, loading a window around it. *Syntax settled in this spec.*
8. **Composer:** the Force chip ([How do Decision-1 routing and the per-message override work?][31]).

### Memory (Library)

1. **Mac:** three columns. Sidebar with search, Core pinned, then Topic notes with line counts and last update. The note as a document with numbered citations and `[[Note]]` links; its header gives update time, lines, messages it rests on and backlinks. A sources pane with the note's Source entries (or the selected line's), each with "Show in Chat" and "Forget this message" ([Prototype: the memory screen][36]).
2. **iPhone:** list (Core card, then notes) → note → line sheet with the line, Edit, Forget line and its sources; a "Sources" button lists all ([Prototype: the memory screen][36]).
3. **Core** has a size meter and no "Forget this note". Writer status sits at the foot of the list ([Prototype: the memory screen][36]).
4. **Derived views:** only Links appear, as `[[Note]]` links and header backlinks. Recent and Timeline stay model-facing. *Settled in this spec.*

### Settings

Grouped in this order on both devices: **Connectors**, **Workflows**, **Gemini**, **Spend**, then **Memory**,
working context and **Help** (user refinement, 2026-12-02). Settings is a category menu: each group opens its own
view, so Connectors opens the connector list and Gemini opens key setup. Workflows contains the Mac login-item status and
"Wake Mac for Workflows" guide. Cache idle is a numeric minutes field with no stepper. Setup and documentation
links, including the AI Studio key page, live together in Help.

## 9. What the build starts from

1. **Delete first:** the first build ticket removes the survey's REMOVE column in one sweep and the app still builds; rewrites and features follow. Git keeps v1. File-by-file sort: [v1 code survey][46-survey] ([Which existing code does the pivot remove, keep or rewrite?][46]).
2. **Removed:** tiers, classifier, taint, Router, Labelling, OpenRouter, LM Studio, MLX/Gemma, the ZweiApple target, Approval, ChatStore and the chat list, the audit log, the EmailSummary experiment; the MLX, huggingface and transformers packages and the LM Studio network exceptions.
3. **Kept:** Gmail, GitHub and X clients; OAuth (Gmail scopes parameterised, X write scopes added); WebAuthSession; keychain stores; connector tools minus tiers; ScriptedProvider; Theme; connector and reply-lifecycle tests.
4. **Rewritten:** ChatEngine is deleted and rebuilt as a Turn runner, Routing, the Writer and a Run runner, lifting its harness setup, reply lifecycle and WorkingStateLock. Hand-rolled CloudKit sync becomes `CKSyncEngine`, keeping the plain/encrypted field split. The kit registers only Google. AppModel, ChatView, SettingsView and RootView become Chat, Library and Settings; ZweiApp becomes the Mac menu-bar login item.
5. **Modules:** ZweiDomain, ZweiSource, ZweiMemory, ZweiConnectors, ZweiEngine. ZweiCloud and ZweiApple go.
6. **Old data:** on first launch the app deletes v1's `Chats` zone records and local files once; the old record types stay unused in the schema.

## Needs a test build

- Delivery of the Post `CKQuerySubscription` through TestFlight and Production, and filtering it on the unencrypted flag ([Research: CloudKit subscriptions as a push channel][38]).
- CloudKit fetch-and-decrypt inside the Notification Service Extension ([How do Posts and Proposals notify on iPhone and Mac?][43]).
- Decision-1 latency (Google publishes none) and the Gemini 429/quota error classifier against live calls ([Research: Gemini models and Decision-1 on AI Studio][25]; [Research: Gemini as a PiDurableKit provider][26]).
- Core placement A against B, using the per-Turn cache and cost figures ([What does each Turn's working context hold, and when does it compact?][41]).

## Not settled here

- None. The user decided on 2026-12-02 that the Workflows screen sits inside **Settings → Workflows**, beside
  the login-item status and the "Wake Mac for Workflows" guide. Later refinements to navigation, grouped Settings
  and Spend presentation are recorded in §7 and §8.

[map]: https://github.com/tejas-kale/Zwei/issues/24
[25]: https://github.com/tejas-kale/Zwei/issues/25 "Research: Gemini models and Decision-1 on AI Studio"
[26]: https://github.com/tejas-kale/Zwei/issues/26 "Research: Gemini as a PiDurableKit provider"
[27]: https://github.com/tejas-kale/Zwei/issues/27 "Research: Calendar access on iOS and macOS"
[28]: https://github.com/tejas-kale/Zwei/issues/28 "Research: local search and CloudKit storage for memory"
[29]: https://github.com/tejas-kale/Zwei/issues/29 "What are memory's parts in Zwei's domain?"
[30]: https://github.com/tejas-kale/Zwei/issues/30 "When and where does the memory Writer run?"
[31]: https://github.com/tejas-kale/Zwei/issues/31 "How do Decision-1 routing and the per-message override work?"
[32]: https://github.com/tejas-kale/Zwei/issues/32 "How do connector writes get confirmed?"
[33]: https://github.com/tejas-kale/Zwei/issues/33 "What is a workflow in the single chat?"
[34]: https://github.com/tejas-kale/Zwei/issues/34 "Where do scheduled runs execute?"
[35]: https://github.com/tejas-kale/Zwei/issues/35 "Prototype: the single-chat timeline on iPhone and Mac"
[36]: https://github.com/tejas-kale/Zwei/issues/36 "Prototype: the memory screen"
[37]: https://github.com/tejas-kale/Zwei/issues/37 "Research: Gemini spend and rate limits on AI Studio"
[38]: https://github.com/tejas-kale/Zwei/issues/38 "Research: CloudKit subscriptions as a push channel"
[39]: https://github.com/tejas-kale/Zwei/issues/39 "How is Source stored and synced?"
[40]: https://github.com/tejas-kale/Zwei/issues/40 "How much of a large tool result does Source keep?"
[41]: https://github.com/tejas-kale/Zwei/issues/41 "What does each Turn's working context hold, and when does it compact?"
[42]: https://github.com/tejas-kale/Zwei/issues/42 "What caps keep Gemini spending in check?"
[43]: https://github.com/tejas-kale/Zwei/issues/43 "How do Posts and Proposals notify on iPhone and Mac?"
[44]: https://github.com/tejas-kale/Zwei/issues/44 "Are event-triggered Workflows part of the pivot?"
[45]: https://github.com/tejas-kale/Zwei/issues/45 "What replaces the audit log?"
[46]: https://github.com/tejas-kale/Zwei/issues/46 "Which existing code does the pivot remove, keep or rewrite?"
[46-survey]: https://github.com/tejas-kale/Zwei/issues/46#issuecomment-7349762891
