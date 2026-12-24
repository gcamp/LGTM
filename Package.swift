// swift-tools-version: 6.0
import PackageDescription

// The app target isn't named LGTM: on a case-insensitive disk its product and module would collide with the `lgtm` CLI's.
let package = Package(
    name: "LGTM",
    platforms: [.macOS("27.0"), .iOS("27.0")],
    products: [
        .executable(name: "LGTMApp", targets: ["LGTMApp"]),
        .executable(name: "lgtm", targets: ["lgtm"]),
        // What the Mac and the iPhone app share: the sealed documents and actions, and the relay client.
        .library(name: "LGTMSync", targets: ["LGTMSync"]),
    ],
    targets: [
        .target(name: "LGTMTypes"),
        .target(name: "LGTMSync", dependencies: ["LGTMTypes"], path: "Sources/LGTMSync"),
        .target(name: "LGTMCore", dependencies: ["LGTMTypes"], path: "Sources/LGTMCore"),
        .executableTarget(
            name: "LGTMApp",
            dependencies: ["LGTMCore", "LGTMSync"],
            path: "Sources/LGTMApp",
            resources: [.copy("Web"), .copy("Icons")]
        ),
        .executableTarget(name: "lgtm", dependencies: ["LGTMCore"], path: "Sources/lgtm"),
        .testTarget(name: "LGTMTests", dependencies: ["LGTMApp", "LGTMCore", "LGTMSync", "lgtm"]),
    ]
)
