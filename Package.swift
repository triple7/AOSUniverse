// swift-tools-version: 5.8
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "AOSUniverse",
    platforms: [
        .iOS("16.1"),
        .macOS("13"),
    ],
    products: [
        .library(
            name: "AOSUniverse",
            targets: ["AOSUniverse"]),
    ],
    dependencies: [
        .package(url: "https://github.com/marmelroy/Zip.git", branch: "master"),
        .package(url: "https://github.com/triple7/SwiftHorizons.git", branch: "main"),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0"),
        .package(url: "https://github.com/triple7/SwiftCelesTrak.git", branch: "main"),
        .package(url: "https://github.com/triple7/SwiftSGP4.git", branch: "main"),
    ],
    targets: [
        .target(
            name: "AOSUniverse",
            dependencies: [
                .product(name: "Zip", package: "Zip"),
                .product(name: "SwiftHorizons", package: "SwiftHorizons"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "SwiftCelesTrak", package: "SwiftCelesTrak"),
                .product(name: "SwiftSGP4", package: "SwiftSGP4"),
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]),
        .testTarget(
            name: "AOSUniverseTests",
            dependencies: ["AOSUniverse"]),
    ]
)
