# Handoff: finishing the Zwei v1 spec

Written 2026-11-29. Spec: tejas-kale/Zwei#2. Draft PR: tejas-kale/Zwei#14 (`v1-integration` → `main`, Auto-fix on).

To resume, start a new session in `/Users/tejaskale/Code/Zwei` and say:

> Read handoff/HANDOFF.md and continue `/implement-spec https://github.com/tejas-kale/Zwei/issues/2` from where it stopped.

## Where we are

6 of 11 tickets are merged into `v1-integration` (tip a2bf3a7).

| Ticket | What | State |
|---|---|---|
| #3 | Walking skeleton | merged (e23e8c9) |
| #4 | Classifier and label chip | merged (fb0ab24) |
| #5 | OpenRouter, zero retention, audit log | merged (c4b4e6d) |
| #9 | CloudKit sync, encrypted fields | merged (e8ede12) |
| #6 | PCC-first routing for P0/P1 | merged (b7ac209) |
| #7 | P2 routing, taint, approval card | merged (a2bf3a7) |
| #8 | Mac LM Studio step | ready |
| #10 | Gmail read-only tool | ready |
| #12 | X read-only tool | ready |
| #11 | Email summary compare screen | blocked by #10 |
| #13 | Settings and setup status | blocked by #8, #10, #12 |

## Status of #7

<!-- STATUS-7 -->
Merged into `v1-integration` (a2bf3a7). 86 engine tests pass, plus 4 and 1 in the other suites. Next up: #8, #10 and #12, in parallel.

Pointers from #7:
- **#8:** add the Mac step at the marked slots in `Router.Availability` and `nextForP2` (`ZweiEngine/Router.swift`), and widen `SetupGap` (`ZweiEngine/ChatEvent.swift`).
- **#10 and #12:** build tools on `ChatTool`, setting its `outputTier` (`ZweiEngine/Tools.swift`), and pass them in `Configuration.tools`.
- **Review gap:** the approval card shows only the chat turns, not the tool results that would also be sent. The spec says it must show "exactly what would be sent" (story 36). Fix this before or during #10, since Gmail results are what reach OpenRouter.
<!-- /STATUS-7 -->

## Next steps

1. #7 is merged; nothing to do here.
2. Start #8, #10 and #12 in parallel, one implementer agent each, in its own worktree.
3. Merge each as it lands; start #11 after #10, and #13 after #8, #10 and #12.
4. Run the `code-review` skill on `v1-integration` against `main`; fix everything in one implementer.
5. Mark tejas-kale/Zwei#14 ready for review. GitHub's default branch is `claude/optimistic-fermi-3thy4w`, not `main`, so the PR's "Closes #N" lines won't fire on merge: close #2–#13 by hand after merging, or change the default branch to `main`.
6. Remove the agent worktrees under `.claude/worktrees/` and the merged `ticket-*` branches.

## How the process runs

- Every implementer works on branch `ticket-N-<slug>` in its own worktree, confirms it's based on `origin/v1-integration`, uses the `tdd` skill, merges the latest `origin/v1-integration` in before reporting, and pushes its branch. It never pushes to `v1-integration` or `main`.
- A merger agent (Sonnet is enough) merges `origin/ticket-N-…` into `v1-integration` with `--no-ff` in a temporary worktree, runs `swift test` and both `xcodebuild` builds, and pushes (never force).
- Commit messages are in British English and end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- Build and test commands: `docs/dev.md` on `v1-integration`. Builds need the Claude Code command sandbox off (or the per-user temp folder `/var/folders/89/mw6zfdsd1kjgcnyh_65y5hx80000gn/` writable); with it on, every Swift build fails.

## Context files

`handoff/notes/` holds copies of what the agents read (the originals in `/tmp/claude-501/zwei-notes/` may be gone):
- `spec.md` and `t3.md`–`t13.md`: the spec and tickets.
- `kit.md`: PiDurableKit API with file pointers (fork tejas-kale/PiDurableKit, pinned at 4e1120b).
- `apple-apis.md`: Foundation Models, PCC, CloudKit encrypted fields.
- `layout.md`: repo layout and build commands (superseded by `docs/dev.md` where they differ).

## Pointers for the remaining tickets

From the implementers' reports (paths under `Packages/ZweiCore/Sources/`):
- **Router:** `ZweiEngine/Router.swift`, a pure function. `Route` cases, an `Availability` struct (add the Mac for #8) and the P2 branch. `ChatEngine.route(for:after:action:)` and `finish` drive it.
- **OpenRouter:** the zero-retention gate is `ZeroRetentionGate.permits` (`ZweiEngine/OpenRouter.swift`), checked in `ChatEngine.call`. The `provider.zdr` / `data_collection` field names come from OpenRouter's docs but haven't been tried against the real service.
- **Audit log:** `ZweiEngine/AuditRecorder.swift` (a kit hook). Classifier calls arrive through `Labelling.report` (`ZweiEngine/Labelling.swift`). **Gap:** the log is a local file only, but the spec says "local and synced". Fix this in #13 or the review.
- **Sync:** record mapping is in `ZweiCloud/ChatRecords.swift` and `ZweiCloud/CloudRecord.swift`. Tool results must use `EncryptedField.toolResults`. The app calls `ChatEngine.refresh()` every 30 s while it's in front; there's no push. Unsigned builds skip CloudKit through `ZWEI_CLOUDKIT` in `project.yml`.
- **PCC entitlement:** its key isn't in the SDK, so the app reads a `ZWEI_PCC` compile flag, which is off.
- **Kit quirks:** auto-retry is off. Retry forks the conversation before the last user message. `abort()` waits on the provider, so the timeout watchdog runs it in the background. Every provider call has a timeout (kit issue 4). There's one harness per SQLite store (kit issue 5).
- **Fakes:** `ScriptedProvider.swift`, and the test helper `Tests/ZweiEngineTests/EngineHarness.swift`.

## Not verified anywhere yet

- Nothing has run on an iPhone or simulator (none on this Mac). Only macOS and generic iOS Simulator builds have been checked.
- Real PCC, real OpenRouter, real CloudKit/iCloud, Keychain sync in a signed build.
- The label chip, approval card, P2 banner and summary screen haven't been seen running.
