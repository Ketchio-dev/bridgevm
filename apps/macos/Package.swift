// swift-tools-version: 5.9
import PackageDescription

// `swift test -c release` checks the optimized app; optimizing the tests themselves only takes longer.
let unoptimized: [SwiftSetting] = [.unsafeFlags(["-Onone"], .when(configuration: .release))]

let package = Package(
    // The package name prefixes the resource bundle the app packager copies
    // (BridgeVMApp_BridgeVMControl.bundle); renaming it changes that path.
    name: "BridgeVMApp",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "BridgeVMControl", targets: ["BridgeVMControl"]),
        .executable(name: "BridgeVMProductE2E", targets: ["BridgeVMProductE2E"]),
    ],
    targets: [
        .target(name: "BridgeVME2EContract"),
        .target(name: "BridgeVMRuntimeIO"),
        .target(name: "BridgeVMWindowProtocol"),
        .executableTarget(
            name: "BridgeVMControl",
            dependencies: ["BridgeVME2EContract", "BridgeVMRuntimeIO", "BridgeVMWindowProtocol"],
            path: "Sources/BridgeVMControl",
            resources: [
                .copy("Resources/windows-boot-seed-vars.fd.gz"),
                .copy("Resources/secureboot-microsoft-windows-transition-aarch64-v1.6.5.json")
            ]
        ),
        .executableTarget(name: "BridgeVMProductE2E", dependencies: ["BridgeVME2EContract"]),
        .testTarget(
            name: "BridgeVMControlTests",
            dependencies: ["BridgeVMControl", "BridgeVME2EContract", "BridgeVMRuntimeIO", "BridgeVMWindowProtocol"],
            path: "Tests/BridgeVMControlTests",
            swiftSettings: unoptimized
        ),
        .testTarget(name: "BridgeVMProductE2ETests", dependencies: ["BridgeVMProductE2E", "BridgeVME2EContract"],
                    swiftSettings: unoptimized)
    ]
)
