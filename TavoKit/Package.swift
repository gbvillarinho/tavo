// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TavoKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "TavoKit", targets: ["TavoKit"]),
        .executable(name: "tavo", targets: ["TavoCLI"]),
        // Shared by the package tests and the app's hosted tests; never linked into shipping targets.
        .library(name: "TavoTestSupport", targets: ["TavoTestSupport"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
    ],
    targets: [
        .target(name: "TavoKit"),
        .executableTarget(
            name: "TavoCLI",
            dependencies: ["TavoKit", .product(name: "ArgumentParser", package: "swift-argument-parser")]
        ),
        .target(
            name: "TavoTestSupport",
            dependencies: ["TavoKit"],
            path: "Tests/TavoTestSupport",
            resources: [.copy("Resources")]
        ),
        .testTarget(name: "TavoKitTests", dependencies: ["TavoKit", "TavoTestSupport"]),
        // Depends on TavoCLI so `swift test` builds the `tavo` binary these tests launch.
        .testTarget(name: "TavoCLITests", dependencies: ["TavoKit", "TavoTestSupport", "TavoCLI"]),
    ]
)
