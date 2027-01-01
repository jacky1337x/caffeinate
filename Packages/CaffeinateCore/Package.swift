// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CaffeinateCore",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "CaffeinateCore",
            targets: ["CaffeinateCore"]
        )
    ],
    targets: [
        .target(
            name: "CaffeinateCore",
            resources: [.process("Resources")],
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny")
            ]
        ),
        .testTarget(
            name: "CaffeinateCoreTests",
            dependencies: ["CaffeinateCore"]
        )
    ]
)
