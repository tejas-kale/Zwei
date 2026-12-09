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

  `ZweiLocalModel` (imports ZweiDomain only) holds the Private Brain's seam; ZweiEngine imports it. The MLX
  runtime is a sibling package, `Packages/ZweiLocalMLX`, which only the app links (see "Private Brain" below).
- `App/`: the SwiftUI app. `AppModel` opens Source, keeps a window of it (newest 100 entries, older pages on scroll
  up) and folds `TurnEvent`s onto it; views render it and send intents. Chat is the main screen; its top-left gear
  opens Settings (on the Mac, the app's own Settings window, one tab per group, with ⌘,; Memory moves to the Chat
  toolbar there). Settings groups Connectors, Workflows, Gemini, Spend, Memory, working context and Help. Memory
  reuses `LibraryView` (Core, Topic notes and their sources). There is no tab bar on either device. Setup links
  live in Help; cache idle uses a numeric minutes field; each view labels Spend estimates once. The composer's
  draft and its microphone button live in `Composer` (`App/Dictation.swift`), which dictates through the injectable
  `Transcriber` boundary: `SpeechAnalyzerTranscriber` on the device (`DictationTranscriber`, models through
  `AssetInventory`), a fake in `AppTests/DictationTests.swift`. Dictation makes no Call.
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
  tools are plain `ChatTool`s; the engine adapts them. Items (#53), Calendar (#54) and Reminders (#77) land here.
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
  entries carry their Source entry's id in `data["zweiSourceID"]`; a Turn's message goes in as kind `zwei.user`,
  after a "[Now: Thursday 3 December 2026, 13:00, Europe/Berlin (UTC+01:00)]" line (`TurnRunner.currentTimeNote`,
  from `Configuration.clock` and `timeZone`) so the model can resolve "Friday"; it goes with the message, not the
  system text, so the cached prefix stays fixed. Source keeps the message as written. A Run's prompt carries the
  same line (`WorkflowRunner.Configuration.calendar`'s time zone). Engine tests compare transcripts through
  `ScriptedRequest.texts` and `ScriptedProvider.receivedMessages`, which drop it.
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
- **Watch Workflows (#64)**: `WatchSpec`, `WatchState` and `WatchPending` in ZweiDomain represent a service
  filter, completed progress and a pending batch. `WatchPoller` in ZweiConnectors previews filters and reads Gmail
  history, Calendar sync tokens and GitHub notifications. Gmail and Calendar search separately with the service
  filter. GitHub accepts whitespace-separated `all:true|false` and `participating:true|false` (both default false);
  unknown, duplicate or non-boolean filters fail before a request. Preview and polling share the parser.
  `WorkflowRunner.pollWatches()` holds and renews the per-Workflow claim, stages the batch before its Run, and
  settles the cursor and handled versions after it finishes. Large pending batches and handled state use assets,
  preserving the claim's save-if-unchanged semantics. Final failures use the batch-derived Post ID and settle
  progress after the failure notice is appended. The Mac polls every five minutes while awake; the iPhone checks
  on initial open and foreground reopen if the Mac's last poll is stale. Filter edits reset progress. Watch draft
  cards show the filter and preview; poll Calls and each Workflow Routing Call go to Activity.
- **Reminders (#77, design note 0004)**: `ZweiConnectors/Reminders/` holds `RemindersClient` (reads: `lists()`,
  `reminders(matching: ReminderQuery)`, `reminder(identifier:)`), the plain models (`RemindersList`, `Reminder`,
  `ReminderAlarm`, `ReminderRecurrence`, `RemindersError`) and `FakeRemindersClient`. `ReminderQuery` (lists by id
  or title, `nil` for every list; completion; inclusive due window; limit) ends every read with `apply(to:)`, so the
  fake and the adapter filter and order alike. `RemindersTools` (`reminders_list_lists`, `reminders_list`,
  `reminders_get`) make one Item per Reminder (`ItemService.reminders`, `ItemKind.reminder`), keyed by the external
  identifier; the full text carries the last-modified date, so each change seen is a new version. Tool calls named
  `reminders_*` are Calls for service `reminders` at quota cost 0. The EventKit adapter, `App/EventKitRemindersClient`,
  asks for full access only on Connect (Settings → Connectors → Reminders, which shows connected, denied or revoked
  with a link to System Settings); Disconnect is a per-device switch in UserDefaults, as the system permission can
  only be withdrawn in System Settings. The Mac build needs the `personal-information.calendars` sandbox entitlement.
- **Reminders Writes (#78)**: `WriteService.reminders` and Write kinds `remindersCreate` (built), `remindersComplete`,
  `remindersUncomplete`, `remindersReschedule`, `remindersEdit`, `remindersDelete` (#79); every one supports Undo.
  `RemindersClient` gains `ensureList(titled:)`, `createReminder(_: ReminderDraft)`, `deleteReminder(identifier:)` and
  `fingerprint(identifier:)` (`Reminder.fingerprint`, for Confirm). `WriteToolRegistry(reminders:remindersSettings:)`
  adds `reminders_create` (`Writes/RemindersWriteTools.swift`); `RemindersWriteSettings` (Zwei list id and name,
  default nudge time, time zone) is read at each create. Governance is unchanged: the call quotes the message's
  `date_words` and `time_words`, which are its material fields, so no date (Zwei's suggested date) or a time the
  message did not give becomes a Proposal, and a date alone takes the default nudge time and runs at once. A named
  `list` is material too; otherwise the Zwei list (by id, else by name, made if missing). Every create gets an
  absolute alarm at its due time; the result reads "Reminder set: call Anna, Fri 09:00" and its Undo runs
  `reminders_delete`. Connect makes the Zwei list; Settings → Connectors → Reminders holds the list picker and the
  default nudge time (UserDefaults, per device).
- **Changing Reminders (#79)**: `RemindersClient` gains `completeReminder`, `uncompleteReminder`,
  `rescheduleReminder(identifier:dueDate:dueIncludesTime:alarms:)` and `editReminder(identifier:title:notes:)`, each
  returning the Reminder as saved (the fake bumps its last-modified date, so the fingerprint changes). Write tools
  `reminders_complete`, `reminders_uncomplete`, `reminders_reschedule`, `reminders_edit` and `reminders_delete` take
  the `reminder_id` the model read in the same Turn. Their previews set `WriteTargetNaming` (ZweiDomain): the
  evaluator then needs that Item read in the Turn, words of its title in the message, no other Reminder read in the
  Turn matched as well (else a Proposal naming the one Zwei means), and, for a Reminder outside the Zwei list, its
  whole title or its list ("List" detail) named. Reschedule quotes date and time words like create; a date alone
  keeps the Reminder's time of day; absolute alarms move with the due time (one is added at the new due time if it
  had none); recurrence is left as it is. Confirm re-reads through `fingerprint(identifier:)`, which compares the
  Reminder's contents without device-local identifiers. Undo:
  complete ↔ un-complete; reschedule runs `reminders_restore_schedule` (earlier due time and alarms); edit puts the
  old title and notes back; delete reads the Reminder just before deleting and its Undo, `reminders_recreate`, makes
  it again from that copy in its list if it still exists, or in the Zwei list. The new Reminder retains the original
  completion date when available. The two Undo-only tools are never offered to the model.
- **Recurring Reminders (#80)**: `reminders_create` takes `repeat_rule` (an iCalendar RRULE subset: FREQ, INTERVAL,
  BYDAY with optional week number such as `1MO`, BYMONTHDAY, BYMONTH, BYSETPOS, COUNT or UNTIL), parsed by
  `ReminderRecurrenceRule` into `ReminderRecurrence`, and `repeat_words`, the message's own words for the rule. Plain
  words ("every first Monday") are a material field, and also stand for the date when `date_words` is empty; vague or
  missing words ("regularly") give the placeholder `(repeat suggested by Zwei)`, so the create becomes a Proposal
  showing the suggested rule. The adapter maps `ReminderRecurrence` both ways to `EKRecurrenceRule`. Reads show the
  rule as the "Repeats" detail; reschedule keeps it; `reminders_recreate` brings it back. `WriteTargetNaming.scopeNoun`
  ("list" for Reminders) means a list counts as named only as a list ("in Reminders", "my Reminders list", "on my
  Shopping list"), so the word "reminders" alone no longer names Apple's default list.
- **Link back and `zwei://` links (#81)**: `reminders_create` takes `source_item` (the Item ID, or service
  reference, of an email, PR or event read in the Turn) and `notes` (one line of context). Its
  `WriteToolSpec.completeArguments` fills in `url` itself: that Item's web link (a `zwei://` link to the Item entry if
  it has none), else `ZweiLink.entry(<Turn's message>)` (a Run's Post, in a Run), so no create lacks one; a `url` from
  the model is replaced. Empty notes become "From the Chat" or "From '<Item title>'". The notes hold the link, then
  that line; the URL field holds the link. Completion runs in the tool for a direct Write and in `beforeTool` before a
  Proposal stores the Write, and is not material to permission. `ToolContext.items` carries the Items read so far in
  the Turn, by Item ID. `ZweiLink` (ZweiDomain) reads and makes `zwei://entry/<id>`; the app registers the `zwei`
  scheme (`CFBundleURLTypes`), and `.onOpenURL` → `AppModel.open(_:)` jumps the Chat to the entry (an Item's tool call
  for an Item), fetching from iCloud first if it has not arrived and waiting for Source on a cold launch. X's OAuth
  callback (`zwei://oauth/x`) is still taken by its sign-in session and ignored by `open`.
- **Suggested Reminders (#82)**: no new mechanism. `reminders_create` takes `suggested` ('yes' when Zwei offers the
  Reminder unasked); its preview then adds the material field `(Reminder suggested by Zwei)`, which no message
  contains, so a suggestion always becomes a Proposal (joining the Turn's one Proposal) even when the message's words
  would otherwise set it, and it shows "Suggested by Zwei". In a Run every Write is staged already. The prompt
  sections `reminders-suggestions` (`WriteToolRegistry.reminderSuggestionGuidance` in a Turn,
  `runReminderSuggestionGuidance` in a Run, when `reminders_create` is offered: a Run needs `reminders` among its
  Workflow's connectors) say to suggest only the user's own, dated commitments, with `source_item` for an email, PR or
  event, and to revise by calling it again, so the new Proposal supersedes the old one. Confirming a Run's Proposal
  acknowledges its Post, as before.
- **Reminder Items in memory (#84)**: nothing Reminders-specific in memory; Reminder Items go through the same paths
  as other Items. Each change read is a new version (the full text carries "Last modified"). The Writer's prompt shows
  an Item entry's details after its text (`MemoryWriter.writerText`), so it sees a Reminder's due date, list and
  status with completion time, and its guidance asks for dates as YYYY-MM-DD. The Timeline still comes only from
  note lines; its ISO date match now also takes the date that opens an ISO time ("2026-12-07T09:00:00Z"), as Item
  details write it. Forget of a Reminder Item works as for any Item (every version wiped, no Reminders call). The
  Item tombstone stays: a later read shows the Reminder to the model in that Turn, but Source stores its entry
  redacted. `ReminderItemsTests` covers versions, the Writer citing a completed Reminder, Timeline and Forget.
- **Workflows that use Reminders (#83)**: `Workflow.connectorServices` (ZweiDomain) lists the connectors a Workflow
  may name, now with `reminders`; `draft_workflow`, `draft_watch` and Settings → Workflows (iPhone and Mac) take it
  from there, with `Workflow.connectorDisplayName` for labels. A Run whose Workflow lists `reminders` is offered the
  `reminders_*` read tools and Write tools (through `ActivityRecorder.connectorService`, as for the others); its
  Writes are staged into the Post's Proposal and its reads are Calls of the Run. The app's `WorkflowRunner` takes the
  Chat's tools and Write registry, so the Mac's Runs read through the same `EventKitRemindersClient`. Reminders is
  not a Watch source: `WatchSpec.supportedServices` is unchanged, `draft_watch` refuses it before any preview and
  points to a Schedule, and nothing Posts when a Reminder falls due. `RemindersWorkflowTests` covers the daily
  08:00 Run, a Workflow without the connector, and drafting.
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

- **Private Brain (#92, tracer #94)**: `ZweiLocalModel` holds `LocalModelRuntime` (`load()`, `unload()`,
  `generate(_: LocalPrompt)` streaming `LocalGenerationEvent`s: text, reasoning, usage; stopping is cancelling the
  stream), `ScriptedLocalModelRuntime` (the fake for tests and previews), `LocalModelFolder` (the weights folder,
  `Zwei/LocalModels/<org>--<repo>` under Application Support) and `LocalModelManager` (#95: `notDownloaded ->
  downloading(progress) -> downloaded`, `failed(reason)`; behind `LocalModelDownloader`, real one
  `HuggingFaceDownloader`). The manager downloads each device's `LocalModelRepository` pinned to a commit, top-level
  files only, checks free space first, resumes `<file>.partial` with a `Range` request, verifies each file against
  the Hub listing's SHA-256 (LFS) or git blob id, excludes files from backup, and writes `.zwei-manifest.json` last:
  downloaded means the manifest is there. `TurnRunner.Configuration.localModel` registers the runtime under `Brain.localProvider`
  (`mlx`) with `Brain.private.modelID` (`LocalModelProvider.swift`): the kit takes in-process models only through its
  Foundation Models provider, so the runtime is wrapped as a Foundation Models `LanguageModel` whose executor turns
  the transcript into a `LocalPrompt` and streams back; Activity, usage, stop and the watchdog work as for Gemini.
  `sendPrivately(_:)` / `retryPrivately()` are the Private toggle (not a Force; `send(_:force:)` takes Gemini Brains
  only): no Routing, no Step-up, origin `private`; a Private Call is a
  `.privateModel` Activity Call (its `brain` is `.private`) at $0 and adds nothing to Spend. `Packages/ZweiLocalMLX`
  (`MLXLocalModelRuntime`) is the only code importing MLX: mlx-swift-lm 3.33.0 and swift-transformers 1.4.0, pinned;
  model-agnostic (loads whatever the folder holds); thinking through the chat template's `enable_thinking` (on for
  the Mac's Qwen3.5-35B-A3B, off for the iPhone's Qwen3.5-4B). It is its own package because SwiftPM cannot build
  MLX's Metal shaders, so `swift test` on ZweiCore never builds it; building the app needs Xcode's Metal Toolchain
  (`xcodebuild -downloadComponent MetalToolchain`), and MLX runs only on a Mac or a device, not in the Simulator.
  The app: `LocalModelSetup.make()` makes the MLX runtime and a manager that loads it; `AppModel.isPrivateOn` is per
  device (UserDefaults `privateBrainOn`), and the toggle is enabled once the weights are downloaded;
  Settings' "Local model" pane (`LocalModelSection`) downloads, cancels and deletes.
  Loading (#96): the manager also owns `downloaded -> loading -> loaded` and back (unload), with
  `failed(.loadFailed)`, driving the runtime as a `LocalModelLoader`. Switching Private on calls `warmUp()` (the Chat
  shows "warming up"); switching it off unloads at once, or when the last Private call ends if one is running; after
  15 minutes with no Private call (an injected clock in tests) it unloads itself. Loads and unloads reach the loader
  one at a time, in order, so an abandoned warm-up never frees a newer load. A Private Turn first awaits
  `localModel.load()` before submitting its call, so a cold load doesn't count against `CallTimeout`'s idle clock;
  Stop ends that wait at once and the load carries on. Private Turns use `manager.runtime(mlx)`, whose every call
  also awaits `prepareForCall()` (joins a warm-up, reloads silently after an unload, holds off the idle unload until
  the call ends). A model that won't load ends the Turn at once with `ReplyFailure.localModelUnavailable`; the failed
  reply offers Retry and a Settings button (`ReplyFailure.pointsToLocalModelSettings`).

## Review fixes and persistence

- **Item bodies:** Source sync includes one `ItemContent` record per version, shared by every referring Item entry.
  Small bodies use encrypted `payload`; large bodies use `payloadAsset`. `CloudKitValueCodec` is shared by Source
  sync and the Memory database. It writes scalars through `encryptedValues` and private assets as regular CKAsset
  fields, which CloudKit encrypts with iCloud Keychain material. Separate field names preserve existing schema types.
  Temporary asset files stay alive through the save and are then removed. Forget persists Item-reference tombstones,
  removes every version and prevents late body or Item-entry replay from restoring forgotten content.
- **Activity retention:** Calls carry an encrypted per-origin sequence. Immutable `ActivityContribution` records now
  hold cumulative origin/month/Brain snapshots with sequence coverage, rather than permanent per-Call spend detail.
  Coverage avoids double-counting when Calls and snapshots arrive out of order. An expired cloud Call is deleted
  after its covering snapshot is saved; superseded snapshots are then removed. Local identity/sequence tombstones
  prevent replay while covered per-Call spend detail is compacted. Pre-sequence legacy cloud Calls are retained to
  preserve spend: this unreleased pivot does not automatically migrate their origin sequence. Historical area
  breakdowns use retained Calls; permanent history is monthly per-Brain totals.
- **AI Studio stops:** hidden, empty-content `aiStudioStopped` / `aiStudioResumed` Source entries preserve stop
  intervals across reopen and sync. Runs due within them settle as missed and are excluded from later catch-up.
  HTTP 402 stops immediately; a first 429 backs off and consecutive persistent 429s stop. `WorkflowClaim` carries
  `missed` and `lastFailureKind`. Successful Chat responses record recovery even without Activity enabled.
- **Compaction:** kit-initiated threshold/overflow compactions run the Writer before choosing what to drop, as cold
  manual compactions already did. Only processed Source entries can leave context.
- **Writes and Alerts:** direct Writes require an affirmative, unconditional instruction, not a quoted example,
  negation or conditional mention. Completed remote Proposal claims project Done before Source sync, and badge
  count uses that same projection. `PostAlertDelivery` injects the notification boundary for app-model tests;
  delivered previews of forgotten Posts are cleared using their preserved Source envelopes.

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
while withholding Source sync. Tests inject silent notification delivery so the non-hosted bundle never calls
`UNUserNotificationCenter`, which requires a real app bundle.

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

The checked-in `docs/cloudkit-schema.ckdb` is a partial historical export, not a schema to import wholesale.
Before a signed Production test, export the actual container and promote the pivot's record types and fields:

- Source zone: `SourceEntry` with queryable `kind` and `phonePushEnabled`, the permitted alert fields,
  `ItemContent` (`payload` encrypted bytes, `payloadAsset` asset), and `MacActivity.lastUsed`.
- Memory zone: Topic notes, the Writer lease, Proposal and Workflow claims. `WorkflowClaim` includes `missed`,
  `lastFailureKind`, encrypted `watchState`/`watchPending`, and their `watchStateAsset`/`watchPendingAsset` alternatives.
- Activity zone: Calls and `ActivityContribution` monthly snapshots, both with encrypted payloads.

Assets cannot be placed in `encryptedValues`: CloudKit encrypts private assets with iCloud Keychain material
itself ([Apple: Encrypting User Data](https://developer.apple.com/documentation/cloudkit/encrypting-user-data)).
Signed schema promotion, actual cross-device delivery and notification-extension decryption remain real-device
validation work; compilation with `ZWEI_CLOUDKIT` alone does not establish them.

## Release metadata check

The notification extension needs its own `CFBundleDisplayName`; the app target's setting does not supply it.
Keep it in `project.yml` under `NotificationService.info.properties`, then regenerate the project.
To catch App Store validation error 90360 in an exported IPA before uploading:

```sh
/usr/bin/python3 scripts/check-notification-metadata.py build/release/ios/export/Zwei.ipa
```

The same check accepts the `Info.plist` inside a freshly built `NotificationService.appex`.
