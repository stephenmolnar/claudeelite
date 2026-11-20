// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ClaudeElite",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Apple's MLX (Apple-Silicon-native inference) + the LLM library built on
        // it. Lets ClaudeElite run open-weight models fully in-process — no server,
        // no daemon, no third-party app.
        // We use only MLXLLM + MLXLMCommon (not MLXHuggingFace), so the default-on
        // FoundationModelsIntegration trait's macOS-27 target never enters our build.
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", branch: "main"),
        // Direct handle on Apple's MLX-Swift so the native (in-process) image
        // generator can use core ops, NN layers, RNG, and fused kernels
        // (quantized matmul, scaled-dot-product attention, RoPE). Pinned to the
        // exact revision mlx-swift-lm already resolves, so no version conflict.
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.31.6"),
        // Concrete HF download client + tokenizer. mlx-swift-lm stays
        // client-agnostic (its HF glue is macros), so we supply these directly
        // and adapt them to MLXLMCommon's Downloader/Tokenizer protocols in
        // MLXInProcess.swift. Versions match the mlx-swift-examples graph.
        .package(url: "https://github.com/huggingface/swift-huggingface.git", exact: "0.9.0"),
        .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.3.3"),
        // Peer-verified Unix-socket transport shared with Vault (secret reads,
        // leak scans, staging found secrets for approval).
        .package(path: "../shared/Socket"),
    ],
    targets: [
        // Obj-C @try/@catch trampoline so AVAudioEngine NSExceptions can't SIGABRT.
        .target(name: "CEObjC", path: "CEObjC"),
        .executableTarget(
            name: "ClaudeElite",
            dependencies: [
                "CEObjC",
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                // Vision-language models (Qwen-VL, Pixtral, Gemma-VL, and VL
                // checkpoints like Qwen3.8-27B). MLXVLM depends only on
                // MLXLMCommon/MLX/MLXNN — NOT MLXFoundationModels — so it doesn't
                // pull in the macOS-27-only target the app was avoiding.
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
                // Native image-generation stack (in-process, no Python).
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "MLXRandom", package: "mlx-swift"),
                .product(name: "MLXFast", package: "mlx-swift"),
                // Grammar-constrained decoding (XGrammar). Lets local guest
                // models be *forced* to emit a valid tool call instead of
                // narrating one in prose — the failure mode that made 4 of 8
                // models score zero in the bake-off.
                .product(name: "MLXGuidedGeneration", package: "mlx-swift-lm"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Tokenizers", package: "swift-transformers"),
                .product(name: "Socket", package: "Socket"),
            ],
            path: "Sources",
            exclude: ["Info.plist"],
            resources: [
                .copy("../Resources")
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        // Auto-screenshots every TCC permission popup the system shows.
        // Screen Recording + Accessibility only — NO microphone/audio.
        // Bundled into Contents/Helpers/ and spawned by the main app on
        // launch so the user never has to remember to start it.
        .executableTarget(
            name: "TCCNotificationScreenshot",
            path: "Helpers/TCCNotificationScreenshot"
        )
    ]
)
