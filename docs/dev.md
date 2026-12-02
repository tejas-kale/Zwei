# Building and testing Zwei

Host: macOS 27, Xcode 27 (Swift 6.4), xcodegen at `/opt/homebrew/bin/xcodegen`. If `xcode-select -p` points at the
Command Line Tools, prefix the commands below with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.

## Layout

The single-chat pivot (design note 0003) is under way: the delete-first sweep (#48) removed tiers, the classifier,
taint, routing, OpenRouter, LM Studio, MLX/Gemma, approvals, the chat store and chat list, the audit log and the email
summary experiment. What is left is a stub that builds and runs while the pivot's modules land.

- `Packages/ZweiCore`: all behaviour, no UI.
  - `ZweiDomain`: Zwei's own types (chats, messages, `ModelID`) and the Gmail, GitHub and X clients with their OAuth
    and Keychain token stores.
  - `ZweiEngine`: `ChatEngine` (a stub: chats in memory only, every call to one configured model), its `ChatEvent`
    stream, the connector tools (`GmailTools`, `XTools`, `GitHubTools`) and `ScriptedProvider`. The only module that
    imports PiDurableKit (pinned by commit in `Package.swift`).
  - `ZweiCloud`: the CloudKit record mapping (`CloudRecord`, plain and encrypted fields kept apart), `CloudKitDatabase`
    and `InMemoryCloudDatabase`. Nothing uses them until sync is rebuilt on `CKSyncEngine`.
- `App/`: the SwiftUI app. `AppModel` folds engine events into view state; views render it and send intents. It
  shows one Chat (in memory, answered by Apple's on-device model, or Private Cloud Compute with `ZWEI_PCC`) and
  Settings with Connections.
- `project.yml`: the xcodegen spec. `Zwei.xcodeproj` is generated and git-ignored.

## Core tests (about 10 s cold, under 2 s warm)

```sh
swift test --package-path Packages/ZweiCore
swift test --package-path Packages/ZweiCore --filter ReplyLifecycleTests   # one suite
```

Engine tests drive `ChatEngine` through its public API against `ScriptedProvider` fakes, which plug into the kit's
provider hook, so the kit's real agent loop runs.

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

The app keeps the kit's per-device working state in Application Support (`~/Library/Application Support/Zwei` for an
unsandboxed build, inside the app's container when sandboxed): `working-state.sqlite`, which must never be synced.
Connector tokens live only in the Keychain, synced through iCloud Keychain.

Private Cloud Compute needs Apple's managed entitlement, whose key is unknown until Apple grants it, so the app reads it
from a compilation condition: builds without `ZWEI_PCC` use the on-device model. Once the entitlement is in
`App/Zwei-*.entitlements`, add `ZWEI_PCC` to `SWIFT_ACTIVE_COMPILATION_CONDITIONS` in `project.yml`.

## Signing and iCloud

Signed builds carry the iCloud entitlement (container `iCloud.com.tejaskale.zwei`). Unsigned builds
(`CODE_SIGNING_ALLOWED=NO`) lack it, and CloudKit crashes an app without it, so `project.yml` sets `ZWEI_CLOUDKIT`
only when code signing is allowed. Nothing syncs at the moment; the condition and entitlements stay for the
`CKSyncEngine` rebuild.
