# Building and testing Zwei

Host: macOS 27, Xcode 27 (Swift 6.4), xcodegen at `/opt/homebrew/bin/xcodegen`. If `xcode-select -p` points at the
Command Line Tools, prefix the commands below with `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.

## Layout

- `Packages/ZweiCore`: all behaviour, no UI.
  - `ZweiDomain`: Zwei's own types (chats, messages, tiers, `ModelID`) and the `ChatStore` port.
  - `ZweiApple`: Apple Foundation Models adapters, starting with `OnDeviceClassifier` (the privacy label). No kit.
  - `ZweiEngine`: `ChatEngine`, its `ChatEvent` stream and `ScriptedProvider`. The only module that imports
    PiDurableKit (pinned by commit in `Package.swift`).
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
per-device store, which must never be synced), and `audit-log.jsonl` (one content-free record per model call). The
OpenRouter key lives only in the Keychain (service `com.tejaskale.zwei.models`, synced through iCloud Keychain); the
OpenRouter model list is in user defaults (`openRouterModels`).
