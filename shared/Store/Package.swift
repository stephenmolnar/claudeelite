// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Store",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Store", targets: ["Store"]),
    ],
    targets: [
        .target(
            name: "Store",
            path: "Sources/Store",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
