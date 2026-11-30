// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "soil-sqlite-swift",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
        .tvOS(.v17),
        .watchOS(.v10),
    ],
    products: [
        .library(
            name: "SoilSQLite",
            targets: ["SoilSQLite"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/DLR-RB/soil-core-swift.git", branch: "main"),
        // Provides SQLite on platforms without a system SQLite3 module
        .package(url: "https://github.com/swiftlang/swift-toolchain-sqlite.git", from: "1.0.13"),
    ],
    targets: [
        .target(
            name: "SoilSQLite",
            dependencies: [
                .product(name: "Soil", package: "soil-core-swift"),
                .product(
                    name: "SwiftToolchainCSQLite",
                    package: "swift-toolchain-sqlite",
                    condition: .when(platforms: [.linux, .windows, .android])
                ),
            ],
            swiftSettings: [
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
            ],
        ),
        // Run with `swift run -c release SoilSQLiteBenchmarks`
        .executableTarget(
            name: "SoilSQLiteBenchmarks",
            dependencies: [
                "SoilSQLite",
                .product(name: "Soil", package: "soil-core-swift"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
            ],
        ),
        .testTarget(
            name: "SoilSQLiteTests",
            dependencies: [
                "SoilSQLite",
                .product(name: "Soil", package: "soil-core-swift"),
            ],
            swiftSettings: [
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
            ],
        ),
    ]
)
