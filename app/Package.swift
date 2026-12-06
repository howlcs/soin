// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "soin",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "soin",
            path: "Sources/soin",
            swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))]
        ),
        .testTarget(name: "soinTests", dependencies: ["soin"], path: "Tests/soinTests"),
    ]
)
