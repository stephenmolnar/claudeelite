// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Socket",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Socket", targets: ["Socket"]),
    ],
    targets: [
        .target(
            name: "Socket",
            path: "Sources/Socket",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
