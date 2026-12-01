// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MeetingAgent",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "MeetingAgentCore", targets: ["MeetingAgentCore"]),
        .executable(name: "MeetingAgent", targets: ["MeetingAgentApp"])
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.31.4"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm.git", exact: "3.31.4"),
        .package(url: "https://github.com/huggingface/swift-huggingface", from: "0.9.0"),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.3.0"),
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.5")
    ],
    targets: [
        .target(
            name: "MeetingAgentCore",
            dependencies: [
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Tokenizers", package: "swift-transformers"),
                .product(name: "FluidAudio", package: "FluidAudio")
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "MeetingAgentApp",
            dependencies: [
                "MeetingAgentCore"
            ]
        ),
        .testTarget(
            name: "MeetingAgentCoreTests",
            dependencies: [
                "MeetingAgentCore"
            ]
        )
    ]
)
