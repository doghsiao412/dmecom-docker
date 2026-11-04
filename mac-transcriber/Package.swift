// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "dmecom-transcriber",
    platforms: [.macOS("26.0")],
    dependencies: [
        // Speaker diarization (who spoke when), runs on-device with Core ML.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.17.7"),
    ],
    targets: [
        .executableTarget(
            name: "dmecom-transcriber",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")]
        ),
    ]
)
