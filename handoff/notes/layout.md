# Recommended Zwei repo layout and build commands

Goal: all behaviour sits in a UI-free SwiftPM package, tested with `swift test` on macOS. Only the engine module
imports PiDurableKit. A thin SwiftUI multiplatform app comes from xcodegen. Today the repo holds only `docs/`.

## Tree

```text
Zwei/
├── project.yml                      # xcodegen spec (app target only)
├── App/                             # SwiftUI views; drives ChatEngine, renders its events
│   ├── ZweiApp.swift
│   ├── Views/…                      # chat list, chat, label chip, approval card, P2 banner, settings, audit, summary-compare
│   ├── Zwei.entitlements            # iCloud (CloudKit container), keychain-access-groups, PCC (key TBD), network client
│   └── Info.plist bits via INFOPLIST_KEY_* build settings
├── Packages/ZweiCore/
│   ├── Package.swift
│   ├── Sources/
│   │   ├── ZweiDomain/              # pure: Tier (P0<P1<P2), ChatTier (rise-only), PrivacyRules (regex), Router (pure fn),
│   │   │                            #   AuditRecord, ProviderRoute, ports (protocols) for classifier/store/audit/gmail/x/reachability/secrets
│   │   ├── ZweiEngine/              # ChatEngine actor + kit adapter. ONLY module that `import PiDurableKit`
│   │   ├── ZweiApple/               # FoundationModels classifier + summariser (imports FoundationModels, not the kit)
│   │   ├── ZweiCloud/               # CloudKit store (CKSyncEngine, encryptedValues) behind ZweiDomain's store port
│   │   ├── ZweiTools/               # Gmail + X HTTP clients (URLSession), OAuth/PKCE, read-cap budget
│   │   └── ZweiSecrets/             # Keychain (synchronizable) wrapper
│   └── Tests/
│       ├── ZweiDomainTests/         # router table, taint, rules — fast, no kit
│       └── ZweiEngineTests/         # drive ChatEngine with FauxProvider fakes + fake ports (the one seam)
└── docs/
```

Why the splits: `ZweiDomain` compiles and tests in seconds with no JS runtime. `ZweiEngine` tests start the kit's
JavaScriptCore runtime, which is slower. Views import `ZweiEngine` and `ZweiDomain` only, never `PiDurableKit` (the
spec says nothing outside the engine imports the kit). The engine's public API takes and returns Zwei types only.

## Package.swift (sketch)

```swift
// swift-tools-version: 6.4          // needed for .iOS(.v27)/.macOS(.v27) (PackageDescription 6.4; verified in ManifestAPI interface)
import PackageDescription
let package = Package(
  name: "ZweiCore",
  platforms: [.iOS(.v27), .macOS(.v27)],
  products: [.library(name: "ZweiCore", targets: ["ZweiDomain", "ZweiEngine", "ZweiApple", "ZweiCloud", "ZweiTools", "ZweiSecrets"])],
  dependencies: [
    .package(url: "https://github.com/tejas-kale/PiDurableKit", revision: "4e1120bbdc7c5329a2f3c05a22bec4b9c9a076bb"),
  ],
  targets: [
    .target(name: "ZweiDomain"),
    .target(name: "ZweiEngine", dependencies: ["ZweiDomain", .product(name: "PiDurableKit", package: "PiDurableKit")]),
    .target(name: "ZweiApple", dependencies: ["ZweiDomain"]),
    .target(name: "ZweiCloud", dependencies: ["ZweiDomain"]),
    .target(name: "ZweiTools", dependencies: ["ZweiDomain"]),
    .target(name: "ZweiSecrets", dependencies: ["ZweiDomain"]),
    .testTarget(name: "ZweiDomainTests", dependencies: ["ZweiDomain"]),
    .testTarget(name: "ZweiEngineTests", dependencies: ["ZweiEngine", "ZweiDomain", .product(name: "PiDurableKit", package: "PiDurableKit")]),
  ]
)
```

- Swift Testing (`import Testing`, `@Test`, `#expect`) is what the kit uses, and it works with `swift test`.
- `ZweiEngineTests` may import PiDurableKit, but only to build `FauxProvider`s and `Models` for injection. It should
  assert on engine events and fake ports, not on kit state. Alternatively, `ZweiEngine` can expose a
  `ChatEngine.testing(fakes:)` factory, so the tests never import the kit.
- Gate the few tests that need real Apple models with `@Suite(.enabled(if: SystemLanguageModel.default.isAvailable))`.

## project.yml (xcodegen 2.49.0 at /opt/homebrew/bin/xcodegen)

```yaml
name: Zwei
options:
  bundleIdPrefix: dev.tejaskale        # adjust
  deploymentTarget: { iOS: "27.0", macOS: "27.0" }
packages:
  ZweiCore: { path: Packages/ZweiCore }
targets:
  Zwei:
    type: application
    supportedDestinations: [iOS, macOS]   # one multiplatform target
    sources: [App]
    dependencies:
      - package: ZweiCore
        product: ZweiCore
    entitlements: { path: App/Zwei.entitlements }
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: dev.tejaskale.zwei
        GENERATE_INFOPLIST_FILE: YES
        SWIFT_VERSION: "6.0"
        DEVELOPMENT_TEAM: <team>       # needed for CloudKit/keychain/PCC on device; omit for CI sim builds
```

Commit `project.yml` and either commit or git-ignore `Zwei.xcodeproj`. Ignoring it (and regenerating it) avoids merge noise.

## Commands

From the repo root:

```sh
# Core: build + tests (headless, macOS host)
swift build --package-path Packages/ZweiCore
swift test  --package-path Packages/ZweiCore                      # all
swift test  --package-path Packages/ZweiCore --filter ZweiDomainTests

# App project
/opt/homebrew/bin/xcodegen generate                               # writes Zwei.xcodeproj

# Build for the iOS Simulator without a booted simulator or CoreSimulatorService
xcodebuild build -project Zwei.xcodeproj -scheme Zwei \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath build/dd CODE_SIGNING_ALLOWED=NO -quiet

# Build for macOS
xcodebuild build -project Zwei.xcodeproj -scheme Zwei \
  -destination 'platform=macOS' -derivedDataPath build/dd CODE_SIGNING_ALLOWED=NO -quiet

# Package tests through xcodebuild instead (same tests, macOS)
xcodebuild test -scheme ZweiCore -destination 'platform=macOS' -derivedDataPath build/dd-core   # run inside Packages/ZweiCore
```

`generic/platform=iOS Simulator` compiles against `iPhoneSimulator27.2.sdk`, which is present. It needs no simulator
runtime, and the kit's own CI uses it (`xcodebuild docbuild … -destination "generic/platform=iOS Simulator"`).
`xcodebuild test` on iOS does need a booted simulator, so on this host keep tests on macOS.

## Status on this host (all of it unverified, because the sandbox blocks it)

Inside the Claude sandbox, **every command above fails before it compiles anything**. Foundation atomic writes stage in
`/var/folders/89/mw6zfdsd1kjgcnyh_65y5hx80000gn/T/`, which is not writable here:

- `swift build/test` fails ("unable to write manifest … Operation not permitted"). It also needs `--disable-sandbox`,
  because `sandbox-exec` cannot nest.
- `xcodegen generate` fails ("You don't have permission to save the file … in the folder T"), tested with a minimal
  `project.yml` in `/tmp/claude-501/zwei-notes/src/probeapp`.
- `xcodebuild` fails (package resolution `permissionDenied`; result bundle cannot be saved to T). It also logs
  CoreSimulatorService/simdiskimaged errors (harmless for `generic/platform=` builds).
- `~/Library/Developer/Xcode/DerivedData` is not writable. Use `-derivedDataPath` inside the repo or under
  `/tmp/sandbox-xcode-501/`.

To unblock implementer agents (the user's decision): add write access for
`/private/var/folders/89/mw6zfdsd1kjgcnyh_65y5hx80000gn` to the sandbox filesystem allowlist, or run builds and tests
outside the sandbox. Until then, agents can write code but cannot run red/green TDD. Expect the first resolve of the
kit to take about 3 s. The first full build time is unknown (the kit's whole CI test run is "about two minutes").
