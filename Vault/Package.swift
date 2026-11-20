// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Vault",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "VaultCore", targets: ["VaultCore"]),
        .executable(name: "Vault", targets: ["Vault"]),
        .executable(name: "vaultd", targets: ["VaultDaemon"]),
        .executable(name: "vault-cli", targets: ["VaultCLI"]),
    ],
    dependencies: [
        .package(path: "../shared/Socket"),
        .package(path: "../shared/Store"),
    ],
    targets: [
        .target(
            name: "VaultCore",
            dependencies: [
                .product(name: "Socket", package: "Socket"),
            ],
            path: "Sources/VaultCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "Vault",
            dependencies: [
                "VaultCore",
                .product(name: "Store", package: "Store"),
            ],
            path: "Sources/Vault",
            resources: [.process("../../Resources")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "VaultDaemon",
            dependencies: ["VaultCore"],
            path: "Sources/VaultDaemon",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "VaultCLI",
            dependencies: ["VaultCore"],
            path: "Sources/CLI",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
