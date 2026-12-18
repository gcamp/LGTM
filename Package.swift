// swift-tools-version: 6.0
import PackageDescription

// The app target isn't named LGTM: on a case-insensitive disk its product and module would collide with the `lgtm` CLI's.
let package = Package(
    name: "LGTM",
    platforms: [.macOS("27.0")],
    targets: [
        .target(name: "LGTMCore", path: "Sources/LGTMCore"),
        .executableTarget(
            name: "LGTMApp",
            dependencies: ["LGTMCore"],
            path: "Sources/LGTMApp",
            resources: [.copy("Web"), .copy("Icons")]
        ),
        .executableTarget(name: "lgtm", dependencies: ["LGTMCore"], path: "Sources/lgtm"),
        .testTarget(name: "LGTMTests", dependencies: ["LGTMApp", "LGTMCore", "lgtm"]),
    ]
)
