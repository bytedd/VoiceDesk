// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VoiceDesk",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "VoiceDeskCore", targets: ["VoiceDeskCore"]),
        .executable(name: "VoiceDesk", targets: ["VoiceDesk"])
    ],
    targets: [
        .target(
            name: "VoiceDeskCore",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "VoiceDesk",
            dependencies: ["VoiceDeskCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "VoiceDeskTests",
            dependencies: ["VoiceDeskCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
