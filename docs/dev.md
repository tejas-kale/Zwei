# Building and testing Zwei

Host: macOS 27, Xcode 27 (Swift 6.4), xcodegen at `/opt/homebrew/bin/xcodegen`. If `xcode-select -p` points at the
Command Line Tools, prefix the commands below with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.

## Layout

The single-chat pivot (design note 0003) is under way. #48 removed v1's tiers, routing, local models, chat list and
audit log; #49 built the walking skeleton: one Chat on Source, Turns on Hydrogen, and the app's three places.

- `Packages/ZweiCore`: all behaviour, no UI. Five modules; arrows are imports.

  ```
  ZweiDomain  <-  ZweiSource  <-  ZweiMemory
      ^               ^               ^
      +-- ZweiConnectors              |
      ^               ^               |
      +---------- ZweiEngine ---------+---> PiDurableKit (only here)
  ```

- `App/`: the SwiftUI app. `AppModel` opens Source, keeps a window of it (newest 100 entries, older pages on scroll
  up) and folds `TurnEvent`s onto it; views render it and send intents. Chat is the main screen; its top-left gear
  opens Settings. Settings groups Connectors, Workflows, Gemini, Spend, Memory, working context and Help. Memory
  reuses `LibraryView` (Core, Topic notes and their sources). There is no tab bar on either device. Setup links
  live in Help; cache idle uses a numeric minutes field; each view labels Spend estimates once.
- `NotificationService/`: iOS notification service extension, fetching the encrypted Post first line when CloudKit is available and retaining the fallback on failure. Its CloudKit diagnostics omit Post content.
- `project.yml`: the xcodegen spec. `Zwei.xcodeproj` is generated and git-ignored.

### Module seams

Each module's public API is its seam; tests drive it there and nowhere else. Later tickets add to a module behind
its seam rather than reaching across.

- **ZweiDomain** (pure types, no I/O): `SourceEntry` (envelope `id`/`kind`/`writtenAt`/`device`/`target`, then
  content fields that are all optional or defaulted, so new kinds can add theirs without breaking stored entries),
  `EntryKind` (an open string set: add `static let`s for Reactions, Items, Posts, Proposals…), `NewEntry` (what you
  append), `ReplyStatus`/`ReplyFailure`, `Brain` (Lite, Hydrogen, Neon with their Gemini model ids) and `ModelID`,
  `ChatTimeline` (the Chat as a view of Source: folds entries onto their target, groups by day; extend the fold for
  Reactions and Proposals here), and `ChatTool`/`ToolContext` (a tool in Zwei's terms; `ToolContext.turn` is the
  Turn's message id).
- **ZweiSource** (`SourceStore`): the per-device Zwei SQLite file. `append(_:)` writes this device's entries, timed
  by its clock but clamped strictly after the newest entry seen; `insert(_:)` takes entries written elsewhere as they
  are (the sync seam for #50; returns `false` for an id already there, so entries are append-only) and bumps
  `reorderCount` when one lands before the newest. Reads in Source order (time written, then device): `newest(_:)`,
  `page(before:limit:)`, `entries(after:)`, `entries(targeting:)`, `newest(_:by:)`, and `search(_:limit:)` over the
  FTS5 table `source_fts` (BM25; #55 builds the Reader's tools on it). `changes()` streams every entry added.
  `localValue(for:)`/`setLocalValue(_:for:)` keep per-device values that never sync (the engine's working-state
  pointer; #50's `CKSyncEngine` state belongs here too). Tables: `source_entries`, `source_fts`, `zwei_local`;
  PiDurableKit's sit in the same file under `SourceStore.kitTablePrefix` (`kit_`). Redaction (Forget, #60) is the
  one rewrite: appending or syncing in a `.forgotten` marker (`NewEntry.forgotten(_:items:)`, payload
  `ForgetPayload`) redacts the listed entries in place (`SourceEntry.redacted(at:)`, `isForgotten`), records them in
  `source_redactions` so a late copy arrives redacted, wipes every `item_contents` version of listed Items, and bumps
  `reorderCount` so the kit conversation rebuilds; `redactedEntryIDs()` lists them. `secure_delete` and FTS5
  `secure-delete` are on so nothing stays in the file. `SourceSync` deletes the redacted entries' CloudKit records;
  the marker carries the redaction to other devices. `deleteKitConversations(keeping:)` clears old kit rows when the
  engine rebuilds.
- **ZweiMemory**: Topic notes, Core, the Writer's tools, the Reader's recall, Recent/Timeline/Links, the Library's
  `NoteDocument` and hand edits, and `Forget` (`preview(_:source:notes:)` / `confirm(_:source:notes:)` for a
  `ForgetTarget`: entry, line or note), reading Source through `SourceStore`.
- **ZweiConnectors**: Gmail, GitHub and X clients, OAuth and Keychain stores, their `ChatTool`s (`GmailTools`,
  `XTools`, `GitHubTools`), and the Gemini key store (`GeminiKeyStore`, `KeychainGeminiKeyStore`). No PiDurableKit:
  tools are plain `ChatTool`s; the engine adapts them. Items (#53) and Calendar (#54) land here.
- **ZweiEngine** (`TurnRunner`): the only module that imports PiDurableKit (pinned by commit in `Package.swift`).
  `TurnRunner.open(Configuration(source:providers:brain:callTimeout:tools:connections:))`, intents `send(_:)`,
  `stop()`, `retry()`, reads `source`, `inFlight`, `missingSetup`, and the `events()` stream of `TurnEvent`
  (`entryAdded`, `replyStarted`, `replyDelta`, `replyRewritten`, `replyEnded`, `toolCalled`, `setupStatusChanged`).
  A reply is written to Source only when its Turn ends (completed, stopped or failed); Retry writes a new reply to
  the same message. Gemini goes through the kit's Google adapter as a `CustomProvider` with the three Brains as
  explicit models and `builtinProviders: false` (`GeminiProvider`); thinking is medium. The kit conversation is
  scratch fed from Source before each Turn and rebuilt when it cannot be trusted (`WorkingConversation.swift`; ADR
  0002). Routing, Force and Step-up (#51) replace `Configuration.brain` with a per-Turn choice in `startTurn`.
  `ScriptedProvider` fakes Gemini through the kit's provider hook for tests and previews; `script(_:usage:)` sets
  a reply's tokens. Working context (#57, `WorkingContextPolicy.swift`): `Configuration.workingContext` holds Core
  placement, the ~128K warm limit, the ~16K verbatim tail and the cache-idle threshold. A cold Turn (Brain changed,
  idle, or almost no cached tokens last time) runs `prepareForCompaction` (the Writer) and compacts before sending;
  `CompactionSummarizer` writes the summary in `beforeCompact` and drops only what `writerCursor` has passed.
  Kit-initiated threshold and overflow compactions also run `prepareForCompaction` in that hook before reading the cursor. Kit
  entries carry their Source entry's id in `data["zweiSourceID"]`; a Turn's message goes in as kind `zwei.user`.
- **Writes (#61)**: Write clients and tools live in `ZweiConnectors/Writes/` (`WriteToolRegistry`, with
  `Fake*WriteClient`s for tests); the domain types (`WriteOperation`, `ProposalPayload`, `WriteResultPayload`) in
  `ZweiDomain/WriteProposal.swift`. In ZweiEngine, `WriteGovernance.swift` holds the `beforeTool` check
  (`WritePermissionEvaluator`), the per-Turn staging (`TurnWriteCoordinator`), plain-yes detection and the CloudKit
  claim (`ProposalClaimManager`); `TurnRunner+Proposals.swift` holds `confirmProposal`, `retryProposal`,
  `cancelProposal` and `undoWrite`. `Configuration` gains `writeRegistry`, `proposalCloud` and `clock`.
  A finished claim returns `.completedElsewhere` before its result syncs; `AppModel` projects that as Done and
  removes the Proposal from Needs you. The real Source result takes precedence once it arrives.
- **Workflows (#62)**: domain types in `ZweiDomain/Workflow.swift`: `Workflow` (prompt, `WorkflowSchedule`,
  connectors, optional pinned Brain, paused, `activeSince`), `WorkflowDraftPayload`, `WorkflowCatalog` (folds
  confirmed `.workflowDraft` entries, each confirmed by a `.workflowConfirm` entry, so Workflows live and sync in
  Source) and `PostState`. `ChatTimeline` folds Post acknowledgement: `postState(for:)`, `needsYouPosts` (the tray)
  and `unacknowledgedPosts(ofWorkflow:)`; a Reaction, a `.postAcknowledge` entry or confirming a Proposal whose
  target is the Post acknowledges it, and `PostPayload.supersedes` marks earlier Posts Superseded. `PostPayload`
  gains `runID`, `dueAt`, `supersedes`, `wasLate`; `NewEntry` gains `id` (a Run's Post id derives from Workflow and
  due time, `WorkflowRunner.postID`). In ZweiEngine: `WorkflowRunner` (`runDue()`; one throwaway in-memory harness
  per Run, compaction off, `contextCap` ~64K, Lite/Hydrogen routing unless pinned, Writes staged into a Proposal
  under the Post), `WorkflowClaimManager` (CloudKit record `WorkflowClaim`), `WorkflowTools` (`draft_workflow`,
  `draft_workflow_deletion`, `list_workflows`, `acknowledge_post`; `confirmDraft(_:in:)`) and `LoginItemReconciler`.
  `SourceStore.entries(ofKinds:)` reads entries by kind. The Mac app (`AppModel.startWorkflowRunner`) calls
  `runDue()` every minute, keeps a `MenuBarExtra`, and registers `SMAppService.mainApp` (`MainAppLoginItem`) while
  any Workflow exists; Settings → Workflows shows its status.
- **Post Alerts (#66)**: `AlertPolicy` owns routing, fallback text and Needs-you count. Source Post records have plain
  `phonePushEnabled`, `suppressMacAlert`, `workflowName` and `alertTitle` fields; Post content stays encrypted. The
  iPhone registers a visible `CKQuerySubscription` for `kind == post AND phonePushEnabled == 1`, separate from the
  sync engine. `MacActivity` in the Source zone carries the most recent Mac input time; an awake Mac refreshes it
  every 30 seconds, and an iPhone checks it before showing a locally written Post. Sync persists each Post's routing
  decision. The notification extension fetches the encrypted first line and logs success or fallback without content.
  Alert registration and extension diagnostics use the `com.tejaskale.zwei` subsystem. CloudKit schema must index
  `SourceEntry.kind` and `SourceEntry.phonePushEnabled` for query subscription predicates; subscription delivery,
  filtering, activity timing and extension decryption require the real-device checks in #67.
- **Watch Workflows (#64)**: `WatchSpec`, `WatchState` and `WatchPending` in ZweiDomain represent a service filter, completed progress and a pending batch. `WatchPoller` in ZweiConnectors previews filters and reads Gmail history, Calendar sync tokens and GitHub notifications. Gmail and Calendar search separately with the service filter; GitHub accepts `all:true` or `all:false`. `WorkflowRunner.pollWatches()` holds and renews the per-Workflow claim, stages the batch before its Run, and settles the cursor and handled versions after it finishes. The Mac polls every five minutes while awake; the iPhone checks on open when the Mac's last poll is stale. Filter edits reset progress. Watch draft cards show the filter and preview; poll Calls go to Activity.
- **Sleep, missed times and the iPhone (#63)**: one late Run covers every Schedule time since the last settled one
  (`WorkflowSchedule.dueTimes(after:through:)`; `WorkflowClaim.previousDueAt`); its Post sets `wasLate` and
  `coveredDueTimes`. A Run's tool calls carry `ToolCallPayload.runAttempt` and its Post `PostPayload.attempt`;
  `RunLeftovers.removed(from:)` (used by `ChatTimeline` and `WorkingConversation.history`) hides tool calls of
  attempts that never posted, so a Run that dies leaves nothing and is redone from scratch once its claim expires.
  `WorkflowRunner.Configuration.overdueAfter` (iPhone: 5 minutes) leaves fresh Runs to the Mac;
  `nextDueTime(after:)` books the iPhone's `BGProcessingTask` (`BackgroundProcessingTask.workflows`, needs the
  network, shares `AppModel.BackgroundSetup` with the Writer's task); the iPhone also runs overdue Runs when the app
  opens or comes to the front. `WakeMacGuide` (ZweiDomain) makes the `pmset repeat` command for Settings → Workflows →
  "Wake Mac for Workflows" (Mac only) and flags when the command you marked as run no longer matches.
- **Workflows screen (#65)**: Settings → Workflows lists the Workflows in force, with pause/resume, edit, delete
  and recent Runs. `WorkflowManagement` applies explicit Settings actions as confirmed Source revisions, using
  the same `WorkflowCatalog` fold as Chat drafts; these sync on both devices. Recent Runs combines Posts with
  Activity's Calls, so a Run without a Post still appears during Activity's 90-day retention. "No Post" does not
  claim a Run has finished: it may be quiet or still running. The login-item status and Mac wake guide stay here.
  A Watch editor uses `WatchPoller.preview` through `AppModel.previewWatch` with the live connector clients,
  without advancing polling progress. Previews appear in Activity. A changed filter must have a successful
  preview matching its current service, sentence and raw filter before `WorkflowManagement.save` accepts it;
  an empty result is a valid preview, and a late response to an older filter cannot enable Save.

## Core tests (about 10 s cold, under 2 s warm)

```sh
swift test --package-path Packages/ZweiCore
swift test --package-path Packages/ZweiCore --filter ReplyLifecycleTests   # one suite
```

Suites: `ZweiDomainTests` (the Chat's timeline fold), `ZweiSourceTests` (order, clamping, append-only, paging, FTS5,
per-device values), `ZweiConnectorsTests` (clients, OAuth, GitHub tools) and `ZweiEngineTests`. Engine tests drive
`TurnRunner` through its public API on in-memory Source against `ScriptedProvider.gemini()` fakes, which plug into
the kit's provider hook, so the kit's real agent loop runs; they never import PiDurableKit.

## App

```sh
xcodegen generate

# macOS
xcodebuild build -project Zwei.xcodeproj -scheme Zwei -destination 'platform=macOS' \
  -derivedDataPath build/dd CODE_SIGNING_ALLOWED=NO -quiet

# iOS Simulator; needs no booted simulator
xcodebuild build -project Zwei.xcodeproj -scheme Zwei -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build/dd CODE_SIGNING_ALLOWED=NO -quiet

open build/dd/Build/Products/Debug/Zwei.app   # run the Mac build
```

The macOS app-model tests compile `AppModel` and its platform adapters directly into a non-hosted test bundle,
without launching the app. They drive the same `start`, `confirmProposal`, `proposalState` and `openProposals`
interfaces as the Chat; the Proposal regression uses two in-memory Sources and a shared fake CloudKit database
while withholding Source sync.

```sh
xcodebuild test -project Zwei.xcodeproj -scheme ZweiAppTests -destination 'platform=macOS' \
  -derivedDataPath build/dd CODE_SIGNING_ALLOWED=NO -quiet
```

To run on a simulator, open `Zwei.xcodeproj` in Xcode and pick an iPhone simulator. Signed builds use team
`NDMG62GXZA` and bundle ID `com.tejaskale.zwei`.

The app keeps its per-device Zwei file in Application Support (`~/Library/Application Support/Zwei` for an
unsandboxed build, inside the app's container when sandboxed): `Zwei.sqlite`, holding Source, its FTS5 index and the
kit's `kit_` tables. The file itself is never synced; Source syncs entry by entry (#50). v1's `working-state.sqlite`
there is left alone until #50 deletes v1's local files. The device's id on its entries is a UUID made once and kept in
UserDefaults (`sourceDeviceID`).

The Chat needs a paid AI Studio key: Settings → Gemini saves it to the Keychain (synced through iCloud Keychain), and
the runner opens once it is there. Connector tokens likewise live only in the Keychain.

## Signing and iCloud

Signed builds carry the iCloud entitlement (container `iCloud.com.tejaskale.zwei`). Unsigned builds
(`CODE_SIGNING_ALLOWED=NO`) lack it, and CloudKit crashes an app without it, so `project.yml` sets `ZWEI_CLOUDKIT`
only when code signing is allowed. Signed builds sync Source and Activity through `CKSyncEngine` (#50/#52) and
save notes, leases and Workflow claims through the private CloudKit database. Unsigned builds use local/in-memory
substitutes, so passing an unsigned build does not verify cross-device CloudKit behaviour.
