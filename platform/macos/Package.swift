// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Tandem",
    platforms: [.macOS("15.0")],
    dependencies: [
        .package(path: "../../vendor/speech-swift")
    ],
    targets: [
        .executableTarget(
            name: "Tandem",
            dependencies: [
                .product(name: "SpeechWakeWord", package: "speech-swift"),
                .product(name: "ParakeetASR", package: "speech-swift"),
                .product(name: "ParakeetStreamingASR", package: "speech-swift"),
                .product(name: "Qwen3ASR", package: "speech-swift"),
                .product(name: "SpeechVAD", package: "speech-swift"),
                .product(name: "AudioCommon", package: "speech-swift"),
            ],
            path: "Sources/Tandem"
        )
    ]
)
