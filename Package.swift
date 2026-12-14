// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "YMSync",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "YMSync", path: "Sources/YMSync")
    ]
)
