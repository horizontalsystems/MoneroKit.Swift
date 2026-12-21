// swift-tools-version:5.5
import PackageDescription

let package = Package(
    name: "MoneroKit.swift",
    platforms: [
        .iOS(.v15),
    ],
    products: [
        .library(
            name: "MoneroKit",
            targets: ["MoneroKit"]
        ),
        .library(
            name: "ZanoKit",
            targets: ["ZanoKit"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", .upToNextMajor(from: "6.0.0")),
        .package(url: "https://github.com/horizontalsystems/HdWalletKit.Swift.git", .upToNextMajor(from: "1.2.1")),
        .package(url: "https://github.com/horizontalsystems/HsCryptoKit.Swift.git", .upToNextMajor(from: "1.3.0")),
        .package(url: "https://github.com/horizontalsystems/HsToolKit.Swift.git", .upToNextMajor(from: "2.0.5")),
    ],
    targets: [
        .target(
            name: "MoneroKit",
            dependencies: [
                "CMonero",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "HdWalletKit", package: "HdWalletKit.Swift"),
                .product(name: "HsToolKit", package: "HsToolKit.Swift"),
            ]

        ),
        .target(
            name: "ZanoKit",
            dependencies: [
                "CZano",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "HdWalletKit", package: "HdWalletKit.Swift"),
                .product(name: "HsCryptoKit", package: "HsCryptoKit.Swift"),
                .product(name: "HsToolKit", package: "HsToolKit.Swift"),
            ]

        ),
        .target(
            name: "CMonero",
            dependencies: ["MoneroBinary"],
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("."),
                .define("BOOST_ERROR_CODE_HEADER_ONLY"),
            ],
            linkerSettings: [
                .linkedLibrary("c++"),
            ]
        ),
        .target(
            name: "CZano",
            dependencies: ["MoneroBinary"],
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("."),
                .define("BOOST_ERROR_CODE_HEADER_ONLY"),
            ],
            linkerSettings: [
                .linkedLibrary("c++"),
            ]
        ),
        .testTarget(
            name: "MoneroKitTests",
            dependencies: [
                "MoneroKit",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "HdWalletKit", package: "HdWalletKit.Swift"),
                .product(name: "HsToolKit", package: "HsToolKit.Swift"),
            ]
        ),
        .testTarget(
            name: "ZanoKitTests",
            dependencies: [
                "ZanoKit",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "HdWalletKit", package: "HdWalletKit.Swift"),
                .product(name: "HsToolKit", package: "HsToolKit.Swift"),
            ]
        ),
        .binaryTarget(
            name: "MoneroBinary",
            url: "https://github.com/horizontalsystems/MoneroKit.Swift/releases/download/frameworks-4/MoneroZano.xcframework.zip",
            checksum: "07f27198593b33d05cff9bf119e7666ebcee141d6e68514af0ab9b080d06eab7"
        ),
    ],
    cxxLanguageStandard: .cxx11
)
