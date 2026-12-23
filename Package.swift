// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OnSite",
    platforms: [.macOS(.v14)],
    products: [
        // The macOS GUI app (build with ./build-app.sh)
        .executable(name: "OnSite", targets: ["OnSite"]),
        // Headless server, handy for testing or running without the GUI
        .executable(name: "messenger-server", targets: ["messenger-server"]),
    ],
    dependencies: [
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.29.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.23.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "4.0.0"..<"5.0.0"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", from: "2.6.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.77.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.29.0"),
    ],
    targets: [
        .target(
            name: "MessengerCore",
            dependencies: [
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdTLS", package: "hummingbird"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "messenger-server",
            dependencies: ["MessengerCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "OnSite",
            dependencies: ["MessengerCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "MessengerCoreTests",
            dependencies: ["MessengerCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
