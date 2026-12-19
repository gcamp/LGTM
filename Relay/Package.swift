// swift-tools-version: 6.0
import PackageDescription

// The phone relay: a dumb store of sealed documents and an action queue. Its own package so the app never links Hummingbird.
let package = Package(
    name: "LGTMRelay",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "lgtm-relay", targets: ["LGTMRelay"])],
    dependencies: [
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.29.0"),
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.0.0"),
    ],
    targets: [
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite", providers: [.apt(["libsqlite3-dev"])]),
        .target(
            name: "RelayCore",
            dependencies: [
                "CSQLite", .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
            ]),
        .executableTarget(name: "LGTMRelay", dependencies: ["RelayCore"]),
        .testTarget(
            name: "RelayCoreTests",
            dependencies: ["RelayCore", .product(name: "HummingbirdTesting", package: "hummingbird")]),
    ]
)
