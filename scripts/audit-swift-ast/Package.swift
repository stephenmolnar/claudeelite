// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "audit-swift-ast",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax.git", from: "600.0.0"),
    ],
    targets: [
        .executableTarget(
            name: "audit-swift-ast",
            dependencies: [
                .product(name: "SwiftSyntax",       package: "swift-syntax"),
                .product(name: "SwiftParser",       package: "swift-syntax"),
                .product(name: "SwiftSyntaxBuilder",package: "swift-syntax"),
            ],
            path: "Sources",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
