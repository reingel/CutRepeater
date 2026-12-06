// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "CutRepeater",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "CutRepeater",
            path: "Sources/CutRepeater",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
