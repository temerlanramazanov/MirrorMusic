// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MirrorMusic",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "MirrorMusic", path: "Sources/MirrorMusic")
    ]
)
