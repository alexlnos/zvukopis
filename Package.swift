// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Zvukopis",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Zvukopis", targets: ["Zvukopis"])],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.8", traits: ["Diarizer"])
    ],
    targets: [
        .binaryTarget(
            name: "CTranscribe",
            url:
                "https://github.com/handy-computer/transcribe.cpp/releases/download/v0.6.0/TranscribeCpp.xcframework.zip",
            checksum: "f28118bb9223a5165319fff039af5ba0c8d645b55840ea9644c7d9ca88363ccd"
        ),
        .target(
            name: "ZvukCore",
            dependencies: [
                "CTranscribe", .product(name: "FluidAudio", package: "FluidAudio"),
            ]),
        .executableTarget(
            name: "Zvukopis", dependencies: ["ZvukCore"],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
            ]),
        .testTarget(
            name: "ZvukCoreTests", dependencies: ["ZvukCore", "Zvukopis"],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@loader_path/../../.."])
            ]),
    ],
    swiftLanguageModes: [.v5]
)
