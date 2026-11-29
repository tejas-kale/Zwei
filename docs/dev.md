# Building and testing Zwei

Host: macOS 27, Xcode 27 (Swift 6.4), xcodegen at `/opt/homebrew/bin/xcodegen`. If `xcode-select -p` points at the
Command Line Tools, prefix the commands below with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.

## Layout

- `Packages/ZweiCore`: all behaviour, no UI.
  - `ZweiDomain`: Zwei's own types (chats, messages, tiers, `ModelID`) and the `ChatStore` port.
  - `ZweiApple`: Apple Foundation Models adapters, starting with `OnDeviceClassifier` (the privacy label). No kit.
  - `ZweiEngine`: `ChatEngine`, its `ChatEvent` stream and `ScriptedProvider`. The only module that imports
    PiDurableKit (pinned by commit in `Package.swift`).
  - `ZweiCloud`: chat sync through the iCloud private database. `SyncedChatStore` (a `ChatStore` with a local copy),
    `ChatRecords` (the record mapping), `CloudKitDatabase` (real) and `InMemoryCloudDatabase` (the fake tests share).
- `App/`: the SwiftUI app. `AppModel` folds engine events into view state; views render it and send intents.
- `project.yml`: the xcodegen spec. `Zwei.xcodeproj` is generated and git-ignored.

## Core tests (about 10 s cold, under 2 s warm)

```sh
swift test --package-path Packages/ZweiCore
swift test --package-path Packages/ZweiCore --filter ReplyLifecycleTests   # one suite
```

Engine tests drive `ChatEngine` through its public API against `ScriptedProvider` fakes, which plug into the kit's
provider hook, so the kit's real agent loop runs. `OnDeviceModelTests` and `OnDeviceClassifierTests` use Apple's real on-device model and are
skipped where the model is unavailable.
`CloudSyncTests` runs two engines (two devices) with separate local stores against one `InMemoryCloudDatabase`, and
checks its recorded writes for which fields went plain and which encrypted.

OpenRouter tests use `ScriptedOpenRouter`, a fake served on the wire through a `URLProtocol` on the engine's own
network session, so they can check each request's model, key and `provider.zdr` routing. Audit tests read the
`InMemoryAuditLog` the engine wrote to.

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

To run on a simulator, open `Zwei.xcodeproj` in Xcode and pick an iPhone simulator. Signed builds use team
`NDMG62GXZA` and bundle ID `com.tejaskale.zwei`.

The app keeps its data in Application Support (`~/Library/Application Support/Zwei` for an unsandboxed build,
inside the app's container when sandboxed): `Chats/` (one JSON file per chat) and `working-state.sqlite` (the kit's
per-device store, which must never be synced), and `audit-log.jsonl` (one content-free record per model call; not
synced yet). The OpenRouter key lives only in the Keychain (service `com.tejaskale.zwei.models`, synced through iCloud
Keychain); the OpenRouter model list is in user defaults (`openRouterModels`).

## Routing

`Router` (`ZweiEngine/Router.swift`) is a pure function from the chat's tier, the reply's failed calls so far, the
user's action (send or "ask a stronger model"), the model the user approved and what is available, to the next model,
an approval request or `stop`. P0 and P1 go to Private Cloud Compute, then down the OpenRouter list. P2 goes
on-device, then to PCC, then to OpenRouter only behind an approval card that covers one call (`ChatEngine.approve` /
`deny`); ticket #8's Mac step is marked in `Router.Availability` and `nextForP2`. `RouterTests` test it alone;
`RoutingTests`, `P2RoutingTests` and `ApprovalTests` drive it through the engine with fakes.

The chat's tier (`ChatSummary.tier`, its taint) is what routes: the highest of its messages' labels (rules included)
and its tool results' declared tiers (`ChatTool.outputTier`). It only rises, is stored with the chat and syncs in the
plain `tier` field; devices merge it by taking the higher. A tool result that makes a chat P2 during an unapproved
OpenRouter call is withheld and the reply routes again at P2 (`CallGuard` in `Tools.swift`). `TaintTests` and
`ToolTaintTests` cover it.

The PCC entitlement's key is unknown until Apple grants it, so the app reads it from a compilation condition: builds
without `ZWEI_PCC` send P0 and P1 straight to OpenRouter, and Settings and each chat say so. Once the entitlement is
in `App/Zwei-*.entitlements`, add `ZWEI_PCC` to `SWIFT_ACTIVE_COMPILATION_CONDITIONS` in `project.yml`. PCC is
unverified on real hardware: tests use a fake that replays the kit's wording for Apple's errors.

## Sync

Signed builds sync chats through the private database of container `iCloud.com.tejaskale.zwei` (zone `Chats`; record
types `Chat` and `Message`). Titles, message text and failure details go in encrypted fields; ids, timestamps, roles,
labels, the model used and outcomes stay plain. The app pulls other devices' changes on launch, when it comes to the
front and every 30 s while it is there (`ChatEngine.refresh()`).

Unsigned builds (`CODE_SIGNING_ALLOWED=NO`) lack the iCloud entitlement, so `project.yml` compiles them without
`ZWEI_CLOUDKIT` and they keep chats on the device. The CloudKit path is unverified until a signed build runs with an
iCloud account: it needs the container created for team `NDMG62GXZA` (automatic signing does this) and, before
TestFlight, the record types deployed to production in the CloudKit console.
