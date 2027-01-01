// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AIWidget",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "AIWidget"),
        .testTarget(name: "AIWidgetTests", dependencies: ["AIWidget"])
    ]
)
