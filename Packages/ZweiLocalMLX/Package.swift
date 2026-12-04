// swift-tools-version: 6.4
import PackageDescription

// ZweiLocalMLX: the Private Brain's MLX runtime (`MLXLocalModelRuntime`, a ZweiLocalModel `LocalModelRuntime`).
// The ONLY Zwei code that imports MLX. It is its own package so that `swift test` on ZweiCore never builds MLX:
// SwiftPM on the command line cannot build MLX's Metal shaders, and MLX cannot run in tests or the iOS Simulator.
// Only the app links it; build it with xcodebuild (which needs Xcode's Metal Toolchain component).
let package = Package(
    name: "ZweiLocalMLX",
    platforms: [.iOS(.v27), .macOS(.v27)],
    products: [
        .library(name: "ZweiLocalMLX", targets: ["ZweiLocalMLX"]),
    ],
    dependencies: [
        .package(path: "../ZweiCore"),
        // Pinned to released versions; bump deliberately. 3.33.0 has no `qwen4_moe` model type, so the Mac's
        // Qwen4-35B-A3B cannot load until a release adds it (mlx-swift-lm PRs #870 and #871).
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.33.0"),
        .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.4.0"),
    ],
    targets: [
        .target(
            name: "ZweiLocalMLX",
            dependencies: [
                .product(name: "ZweiCore", package: "ZweiCore"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),
    ]
)
