// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "StreamifyCore",
    platforms: [
        .iOS(.v15)
    ],
    products: [
        .library(name: "StreamifyCore", targets: ["StreamifyCore"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1")
    ],
    targets: [
        // Only used on Linux, where the tests run. iOS has the Compression framework.
        .systemLibrary(name: "CZlib", pkgConfig: "zlib"),
        .target(
            name: "StreamifyCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .target(name: "CZlib", condition: .when(platforms: [.linux]))
            ]
        ),
        .testTarget(
            name: "StreamifyCoreTests",
            dependencies: [
                "StreamifyCore",
                .target(name: "CZlib", condition: .when(platforms: [.linux]))
            ]
        )
    ]
)
