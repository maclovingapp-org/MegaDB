// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MegaDBEngine",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "MegaDBEngine",
            targets: ["MegaDBEngine"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/duckdb/duckdb-swift", from: "1.1.0")
    ],
    targets: [
        .target(
            name: "MegaDBEngine",
            dependencies: [
                .product(name: "DuckDB", package: "duckdb-swift")
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedLibrary("z")
            ]
        ),
        .testTarget(
            name: "MegaDBEngineTests",
            dependencies: ["MegaDBEngine"]
        )
    ]
)
