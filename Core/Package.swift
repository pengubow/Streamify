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
        // Only used on Linux, where the tests run. iOS has its own versions of these.
        .systemLibrary(name: "CLinux", pkgConfig: "zlib"),
        .systemLibrary(name: "CMPV", pkgConfig: "mpv"),
        .target(
            name: "StreamifyCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .target(name: "CLinux", condition: .when(platforms: [.linux]))
            ]
        ),
        .testTarget(
            name: "StreamifyCoreTests",
            dependencies: [
                "StreamifyCore",
                .product(name: "GRDB", package: "GRDB.swift"),
                .target(name: "CLinux", condition: .when(platforms: [.linux])),
                .target(name: "CMPV", condition: .when(platforms: [.linux]))
            ]
        )
    ]
)
