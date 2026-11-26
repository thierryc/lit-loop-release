// swift-tools-version: 6.1
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "swift-huggingface",
    platforms: [
        .macOS(.v13),
        .macCatalyst(.v16),
        .iOS(.v16),
        .watchOS(.v9),
        .tvOS(.v16),
        .visionOS(.v1),
    ],
    products: [
        .library(
            name: "HuggingFace",
            targets: ["HuggingFace"]
        ),
        .library(
            name: "HuggingFaceOAuth",
            targets: ["HuggingFaceOAuth"]
        ),
    ],
    traits: [
        .trait(
            name: "Xet",
            description: "Enable Xet transport support.",
        )
    ],
    dependencies: [
        .package(url: "https://github.com/mattt/EventSource.git", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.2.0"),
        .package(url: "https://github.com/huggingface/swift-xet.git", from: "1.0.0"),
    ],
    targets: [
        .target(
            name: "HuggingFace",
            dependencies: [
                .product(name: "EventSource", package: "EventSource"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Xet", package: "swift-xet", condition: .when(traits: ["Xet"])),
            ],
            path: "Sources/HuggingFace",
            swiftSettings: [
                .define("HUGGINGFACE_ENABLE_XET", .when(traits: ["Xet"]))
            ]
        ),
        .target(
            name: "HuggingFaceOAuth",
            dependencies: ["HuggingFace"],
            path: "Sources/HuggingFaceOAuth"
        ),
    ]
)
