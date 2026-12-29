// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "HealthSyncCore",
    platforms: [
        .macOS(.v13),
        .iOS(.v17),
        .watchOS(.v10),
    ],
    products: [
        .library(name: "HealthSyncCore", targets: ["HealthSyncCore"]),
        .executable(name: "health-replay", targets: ["HealthReplayCLI"]),
    ],
    targets: [
        .target(name: "HealthSyncCore", path: "Sources/HealthSyncCore"),
        .executableTarget(
            name: "HealthReplayCLI",
            dependencies: ["HealthSyncCore"],
            path: "Sources/HealthReplayCLI"
        ),
        .testTarget(
            name: "HealthSyncCoreTests",
            dependencies: ["HealthSyncCore"],
            path: "Tests/HealthSyncCoreTests"
        ),
    ]
)
