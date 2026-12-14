// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ShotPolish",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "ShotPolish", path: "Sources/ShotPolish")
    ]
)
