// swift-tools-version: 6.4
import PackageDescription

// ZweiCore holds all of Zwei's behaviour, with no UI. Module seams (see docs/dev.md):
//
// - ZweiDomain: pure Zwei types: Source entries, the Chat's timeline fold, Brains, tool shapes. No I/O.
// - ZweiSource: Source on disk: the per-device Zwei SQLite file (entries, FTS5, per-device local state).
// - ZweiMemory: Topic notes, Core and the Writer (empty until those tickets land).
// - ZweiConnectors: Gmail, GitHub and X clients, their OAuth and Keychain stores, their tools, and the Gemini key store.
// - ZweiLocalModel: on-device models in Zwei's terms: the LocalModelRuntime seam and its fake, the weights folder,
//   LocalModelManager (download from Hugging Face, verify, delete; load into memory and unload).
//   No MLX: the MLX runtime lives in the sibling package Packages/ZweiLocalMLX, which only the app links, so
//   `swift test` here never builds MLX or its Metal shaders.
// - ZweiEngine: the Turn runner. The ONLY module that imports PiDurableKit; its public API uses Zwei types only.
let package = Package(
    name: "ZweiCore",
    platforms: [.iOS(.v27), .macOS(.v27)],
    products: [
        .library(
            name: "ZweiCore", targets: [
                "ZweiDomain", "ZweiSource", "ZweiMemory", "ZweiConnectors", "ZweiLocalModel", "ZweiEngine",
            ]),
    ],
    dependencies: [
        // The PiDurableKit fork, pinned to a commit. Bump deliberately, never by branch.
        .package(url: "https://github.com/tejas-kale/PiDurableKit", revision: "4e1120bbdc7c5329a2f3c05a22bec4b9c9a076bb"),
    ],
    targets: [
        .target(name: "ZweiDomain"),
        .target(name: "ZweiSource", dependencies: ["ZweiDomain"]),
        .target(name: "ZweiMemory", dependencies: ["ZweiDomain", "ZweiSource"]),
        .target(name: "ZweiConnectors", dependencies: ["ZweiDomain"]),
        .target(name: "ZweiLocalModel", dependencies: ["ZweiDomain"]),
        .target(
            name: "ZweiEngine",
            dependencies: [
                "ZweiDomain", "ZweiSource", "ZweiMemory", "ZweiConnectors", "ZweiLocalModel",
                .product(name: "PiDurableKit", package: "PiDurableKit"),
            ]
        ),
        .testTarget(name: "ZweiDomainTests", dependencies: ["ZweiDomain"]),
        .testTarget(name: "ZweiSourceTests", dependencies: ["ZweiSource", "ZweiDomain"]),
        .testTarget(name: "ZweiMemoryTests", dependencies: ["ZweiMemory", "ZweiSource", "ZweiDomain"]),
        .testTarget(name: "ZweiConnectorsTests", dependencies: ["ZweiConnectors", "ZweiDomain"]),
        .testTarget(name: "ZweiLocalModelTests", dependencies: ["ZweiLocalModel", "ZweiDomain"]),
        // Engine tests drive TurnRunner's public API only. They do not import PiDurableKit: fakes come from
        // ZweiEngine's ScriptedProvider, which plugs into the kit's provider hook so the real agent loop runs.
        .testTarget(
            name: "ZweiEngineTests",
            dependencies: ["ZweiEngine", "ZweiMemory", "ZweiSource", "ZweiConnectors", "ZweiLocalModel", "ZweiDomain"]),
    ]
)
