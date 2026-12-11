// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PRDesk",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "PRDesk",
            path: "Sources/PRDesk",
            resources: [.copy("Review/Web")]
        ),
        .testTarget(name: "PRDeskTests", dependencies: ["PRDesk"]),
    ]
)
