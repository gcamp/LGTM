// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PRDesk",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "LGTMCore", path: "Sources/LGTMCore"),
        .executableTarget(
            name: "PRDesk",
            dependencies: ["LGTMCore"],
            path: "Sources/PRDesk",
            resources: [.copy("Review/Web")]
        ),
        .executableTarget(name: "lgtm", dependencies: ["LGTMCore"], path: "Sources/lgtm"),
        .testTarget(name: "PRDeskTests", dependencies: ["PRDesk", "LGTMCore", "lgtm"]),
    ]
)
