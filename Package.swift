// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Sottovoce",
    platforms: [.macOS(.v14)],
    dependencies: [
        // On-device ASR: Parakeet Ultra on CoreML / Apple Neural Engine. No
        // traits: text-to-speech, speaker labels and text normalisation would
        // more than double the size of the app.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.8", traits: []),
    ],
    targets: [
        .executableTarget(
            name: "Sottovoce",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            path: "Sources/Sottovoce"
        ),
        .testTarget(
            name: "SottovoceTests",
            dependencies: ["Sottovoce"],
            path: "Tests/SottovoceTests"
        ),
    ],
    swiftLanguageModes: [.v5]
)
