# What PiDurableKit offers for scheduled runs

Research for issue #17 (child of map #15). Date: 29 November 2026.

## Short answer

The kit already has the durable building blocks: a task can sleep until a wall-clock time and the sleep survives restarts, tasks can own child tasks and child conversations, and typed documents keep state per task, per conversation or per harness. It has **no recurrence or calendar** (no cron, no "every day at 8"); a recurring run would be a task that loops through phases and sleeps until the next 8 AM, with the app computing that date. **None of this is reachable from Zwei today**: `ChatEngine` installs no task types, opens the harness without `onWake`/`timer`, and exposes no API for it. On iOS the kit's default timers will not fire while the app is suspended, so a scheduled run also needs the app to wake itself (the kit's `onWake` hook exists for exactly this). For unattended runs, kit issue #4 (an hour-long stall on a dead connection) is partly covered by Zwei's own watchdog, and #5 (two harnesses on one store) is covered only within one process.

## Sources

- PiDurableKit fork `tejas-kale/PiDurableKit`, pinned at `4e1120bbdc7c5329a2f3c05a22bec4b9c9a076bb` (`Packages/ZweiCore/Package.swift:18`). The checkout under `Packages/ZweiCore/.build/checkouts/PiDurableKit` was at that commit (its `.git/HEAD`). Kit paths below are relative to that checkout.
- Bundled pi-durable docs: `Sources/PiDurableKit/Resources/Documentation/pi-durable/README.md` (shortened to `pi-durable/README.md`).
- Zwei at `9004029` (paths relative to the repo root).
- Upstream issues: the fork has issues disabled (`gh issue list --repo tejas-kale/PiDurableKit`), so issues live on its parent `finnvoor/PiDurableKit` (`gh api repos/tejas-kale/PiDurableKit --jq .parent.full_name`).

## 1. What the kit provides

### Durable timers (sleeps)

- A task phase can end asleep: `TaskRun.sleep(until:then:)` stores the sleep and the checkpoint to resume in; "the sleep survives restarts" (`Sources/PiDurableKit/Tasks.swift:310-317`). The same sleep can be committed with other writes as `NextState.sleeping(_:until:)` (`Tasks.swift:146-148`).
- There is no sleep in the middle of a phase; work after the wait goes in the next phase, and what it needs goes in the checkpoint (`pi-durable/README.md:162`; the old mid-phase `sleep(until:)` is marked unavailable at `Tasks.swift:319-320`).
- Deadlines are stored on the harness clock, so every process opening the same storage must use the same clock (`Sources/PiDurableKit/Harness.swift:227-228`; `pi-durable/README.md:164`).
- `TaskRun.timer(after:_:)` is **not** durable: it paces work inside a phase and is disarmed when the phase ends (`Tasks.swift:322-330`).
- Waking up: by default the harness arms dispatch timers to resume sleeping tasks (`Harness.swift:229-231`, `642-653`). With `onWake`, it arms none and instead tells the app when it next needs a process (`Wake.active`, `Wake.at`); the app schedules its own wake-up and calls `resume()` (`Harness.swift:232-234`, `469-479`; `Wake` at `Sources/PiDurableKit/Reports.swift:118-130`). The docs show the pattern for an evictable host (a Cloudflare Durable Object alarm, `pi-durable/README.md:166-206`).
- Timer delays are clamped, so huge or infinite delays no longer crash (`Sources/PiDurableKit/Runtime/Runtime.swift:631-633`; upstream issue #2, closed, PR #10 merged).

### Scheduled or recurring runs

- **No recurrence exists.** Neither the Swift sources nor the bundled README mention cron, recurrence or calendars (searched `cron|recurr|repeat|calendar|timezone` across `Sources/PiDurableKit/*.swift`, `JS/src` and `pi-durable/README.md`; the only "interval" hits are progress-commit intervals at `README.md:416`, `502`).
- What does exist is enough to build one: a `TaskType` is a durable state machine of named phases (`Tasks.swift:9-75`), so a "daily" task can cycle `wait → run → wait`, computing the next 8 AM itself (in the user's time zone, which the kit does not model) and calling `sleep(until:then:)` each time.
- A phase can start a model run by submitting to a conversation through `TaskRun.conversation(_:)` → `ConversationHandle.submit(_:whenBusy:requestId:entry:)` (`Tasks.swift:278-281`; `Sources/PiDurableKit/Transaction.swift:372-409`). `requestId` deduplicates, so a phase rerun after a crash does not submit twice (`Sources/PiDurableKit/Conversation.swift:53-58`; `pi-durable/README.md:129-136`). `TaskRun.memo(_:default:)` keeps such a key stable across reruns (`Tasks.swift:247-251`).
- Restarts and crash loops: unfinished work stays pending and `resume()` continues it (`pi-durable/README.md:127`). A task cut off by crashes `restartLimit` times in a row (default 5) is parked until `Harness.retryTask(_:)` (`Sources/PiDurableKit/Settings.swift:236-240`; `Harness.swift:520-524`; `pi-durable/README.md:216`).
- Inspection: `Harness.inspect()`, `taskGraph()` and `taskGraphs()` show live tasks, sleeping ones with their `until` (`Harness.swift:538-551`; `Tasks.swift:566-637`).

### Child conversations and child tasks

- `Harness.createConversation(ownedBy:agent:initialize:)`: a task-owned conversation copies its owner's agent and is aborted with its owner (`Harness.swift:342-357`). The same from inside a commit: `Transaction.createConversation(ownedBy:)` and `fork(_:at:ownedBy:)` (`Transaction.swift:180-188`); `Conversation.fork(at:ownedBy:agent:)` (`Conversation.swift:136`).
- Child tasks: `Transaction.createTask(_:input:in:ownedBy:background:abandonOnRestart:...)` (`Transaction.swift:204-228`); a parent can wait on them with `NextState.waiting(_:on:policy:)` (`Tasks.swift:144-145`, `182-188`), list them (`ownedTasks()`, `Tasks.swift:267-271`) and abort them (`abortOwned`, `Tasks.swift:273-276`). `background: true` survives the conversation's abort (`Transaction.swift:212`).
- Listing: `Harness.conversations(ownedBy:ownerConversation:...)` (`Harness.swift:359-368`). The docs' subagent example shows the pattern end to end (`pi-durable/README.md:636-660`).

### State kept between runs

- `Document<Value>` is typed state committed atomically next to the transcript, scoped to a conversation, the whole harness (`.session`) or one task (`.task`), optionally keyed as a family and versioned with `migrate` (`Sources/PiDurableKit/Document.swift:3-75`). Read and change it with `Harness.document`/`update`/`values`/`retire` (`Harness.swift:553-618`), `Conversation.document`/`update` (`Conversation.swift:264-280`) or, inside a task, `TaskRun.document`/`values` (`Tasks.swift:338-350`).
- A task's checkpoint is itself durable state between phases (`Tasks.swift:3-7`, `195-196`).
- For "carry unacknowledged commits into the next run", a `.session` or `.task` document holding the unacknowledged set fits directly; the kit has no notion of "acknowledged", so the app defines and writes it.

## 2. What is reachable from Zwei's `ChatEngine` today

`ZweiEngine` is the only module importing the kit (`Packages/ZweiCore/Package.swift:8`, `22-25`), and `ChatEngine`'s public API uses Zwei types only (`Package.swift:8`; `Packages/ZweiCore/Sources/ZweiEngine/ChatEngine.swift:10-11`). So nothing above is reachable from the app without new `ChatEngine` API.

| Kit capability | Used by Zwei? | Evidence |
|---|---|---|
| Durable storage (SQLite) | Yes, per-device working state, never synced | `ChatEngine.swift:25-29`, `208-213`; `App/AppModel.swift:751` |
| Task types / sleeps | No: extensions are only `zwei-audit` and `zwei-tools`, both without `tasks:` | `ChatEngine.swift:217-231`; `Extension.init(... tasks:)` at kit `Extensions/Extension.swift:25-42` |
| `onWake` / `timer` / `clock` | No: `Harness.open(storage, models:, extensions:, settings:)` only, so default dispatch timers and `resume: true` | `ChatEngine.swift:233-234`; defaults at kit `Harness.swift:240-253` |
| Documents | No `Document` defined anywhere in `ZweiEngine` | `grep -n 'Document(' Packages/ZweiCore/Sources/ZweiEngine` finds none |
| Child/ownerless conversations | Yes, ownerless only: per-chat conversations, forks on retry, and one-off summarise conversations | `ChatEngine.swift:1249-1283`; `EmailSummary.swift:54-60` |
| Restart behaviour | Zwei **aborts** interrupted replies rather than resuming them | `ChatEngine.swift:171-174`, `239-248` |

Consequences for a scheduled run:

- Zwei's chat history lives in its own `ChatStore` (synced via CloudKit), not in the kit; kit conversation IDs are stored per chat as `workingState` (`Packages/ZweiCore/Sources/ZweiDomain/ChatStore.swift:10`; `ChatEngine.swift:1280-1282`). A scheduled run's output would have to be copied into a Zwei chat by the engine; the kit will not do it.
- On open, Zwei aborts only conversations behind chats with a streaming message (`ChatEngine.swift:239-248`). A scheduled task's own conversation would instead be resumed by the kit (`resume` defaults to `true`, kit `Harness.swift:223`, `246`), so the engine's restart rules would need a case for it.
- The app has no background-execution code: no `BGTaskScheduler`, `BackgroundTasks` or `UNUserNotificationCenter` in `App/` or `Packages/` (searched outside `.build`).

## 3. What is missing for "every day at 8 AM, summarise my commits; carry unacknowledged ones forward"

1. **A trigger that fires at 8 AM when the app is not in the foreground.** The kit's default timers are in-process dispatch timers (`Harness.swift:642-653`); it leaves waking a suspended or killed process to the host via `onWake` + `resume()` (`Harness.swift:232-234`, `469-473`). Zwei would need to pass `onWake`, translate `Wake.at` into an OS background request, and call `resume()` when it runs. No such code exists (section 2). Whether iOS runs it near 8:00 is up to the OS and was not researched here.
2. **Recurrence and time-zone logic.** The kit has none (section 1); the task must compute the next local 8 AM itself.
3. **A `TaskType` and a `ChatEngine` intent to create, list and cancel schedules.** None exists; `ChatEngine`'s intents are chat-only (`ChatEngine.swift:13-15`).
4. **A commit-listing tool.** Zwei's GitHub tools are `github_list_repos`, `github_search_issues`, `github_get_issue` and `github_list_notifications` (`Packages/ZweiCore/Sources/ZweiEngine/GitHubTools.swift:20`, `32`, `48`, `72`); none lists commits.
5. **State for "unacknowledged".** A `.session`- or `.task`-scoped `Document` can hold it (kit `Document.swift:17-24`), but Zwei must define what acknowledging means, the UI to do it, and how that reaches the kit. Note kit state is per device and never synced (`ChatEngine.swift:25`), so an acknowledgement made on the Mac would not reach an iPhone's schedule unless it goes through Zwei's synced `ChatStore` instead.
6. **Routing, privacy and audit for an unattended call.** Every reply today goes through `Router`, the privacy labeller and the audit log inside `ChatEngine` (`ChatEngine.swift:17-19`; zero-retention gate, audit recorder and call guard set up at `215-218`); a task submitting straight to a kit conversation would bypass the engine's per-call watchdog and router unless the engine drives it.

## 4. Kit issues that affect unattended runs

All on `finnvoor/PiDurableKit`, checked 29 November 2026 (`gh issue list --repo finnvoor/PiDurableKit --state all`).

| Issue | State | Effect on unattended runs | Status in Zwei |
|---|---|---|---|
| **#4** Model requests can hang for an hour on a stalled connection | Open (PRs #8, #12 closed unmerged) | `Network.start` sets `request.timeoutInterval = 60 * 60`, overriding the session's own timeout (kit `Sources/PiDurableKit/Runtime/Network.swift:29`, still present at the pin). An unattended run on a dead connection could hold its turn for up to an hour. `Settings.Stream.timeout` is unset by default (kit `Settings.swift:8-9`) and Zwei does not set it (`ChatEngine.swift:426-429`). | Mitigated for engine-driven calls only: `ChatEngine.drive` aborts after 30 s idle or 3 min total (`ChatEngine.swift:1136-1183`; `ChatEvent.swift:46-56`). A kit task submitting on its own would not get that watchdog. |
| **#5** Two harnesses can open the same storage and run its tasks twice | Open (PRs #9, #13 closed unmerged) | "One process owns a storage at a time; there is no cross-process locking" (`pi-durable/README.md:790`); nothing in the kit takes a lock (no `flock` in `Sources/PiDurableKit`). If an App Intent, widget or background launch opens the same SQLite file in another process, both resume unfinished runs and tool calls run twice. | Covered within one process only: `WorkingStateLock` is an in-memory set of paths (`ChatEngine.swift:1352-1371`). A second process is not stopped. |
| #2 Infinite or huge timer delays crash the process | Closed (PR #10 merged) | A far-future sleep could have crashed the app. | Fixed at the pin: delays clamped (`Runtime.swift:631-633`). |
| #3 A response chunk that cannot be passed to JavaScript is dropped without an error | Closed (PR #11 merged) | Silent truncation of a summary. | Fixed upstream; not re-verified at the pin. |

## Open questions

- How a suspended iOS app reliably wakes near 8 AM (BackgroundTasks budgets, notification-triggered runs, or running schedules on the Mac only). Not covered by the kit; needs its own research.
- Whether scheduled runs should live in kit tasks at all, or be driven by `ChatEngine` from a Zwei-level schedule so routing, privacy labels, the watchdog and sync keep working unchanged.
