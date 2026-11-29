// swift-tools-version: 6.4
import PackageDescription

// ZweiCore holds all of Zwei's behaviour, with no UI.
//
// - ZweiDomain: pure Zwei types (chats, messages, tiers, the chat store port). No PiDurableKit, no Apple AI frameworks.
// - ZweiApple: Apple Foundation Models adapters (the on-device privacy classifier) behind ZweiDomain's ports.
// - ZweiEngine: the chat engine. The ONLY module that imports PiDurableKit; its public API uses Zwei types only.
// - ZweiCloud: chat sync through the iCloud private database (CloudKit), behind ZweiDomain's ChatStore port.
let package = Package(
    name: "ZweiCore",
    platforms: [.iOS(.v27), .macOS(.v27)],
    products: [
        .library(name: "ZweiCore", targets: ["ZweiDomain", "ZweiEngine", "ZweiApple", "ZweiCloud"]),
    ],
    dependencies: [
        // The PiDurableKit fork, pinned to a commit. Bump deliberately, never by branch.
        .package(url: "https://github.com/tejas-kale/PiDurableKit", revision: "4e1120bbdc7c5329a2f3c05a22bec4b9c9a076bb"),
    ],
    targets: [
        .target(name: "ZweiDomain"),
        .target(
            name: "ZweiEngine",
            dependencies: ["ZweiDomain", .product(name: "PiDurableKit", package: "PiDurableKit")]
        ),
        // Apple's own AI frameworks (the on-device privacy classifier). No PiDurableKit.
        .target(name: "ZweiApple", dependencies: ["ZweiDomain"]),
        .target(name: "ZweiCloud", dependencies: ["ZweiDomain"]),
        .testTarget(name: "ZweiDomainTests", dependencies: ["ZweiDomain"]),
        .testTarget(name: "ZweiAppleTests", dependencies: ["ZweiApple", "ZweiDomain"]),
        // Engine tests drive ChatEngine's public API only. They do not import PiDurableKit: fakes come from
        // ZweiEngine's ScriptedProvider, which plugs into the kit's provider hook so the real agent loop runs, and
        // from ZweiCloud's InMemoryCloudDatabase, a fake iCloud private database shared by several engines.
        .testTarget(name: "ZweiEngineTests", dependencies: ["ZweiEngine", "ZweiDomain", "ZweiCloud"]),
    ]
)
