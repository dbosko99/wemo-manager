// swift-tools-version: 6.0
// Wemo Manager for macOS: a local-only Wemo manager (no cloud, no accounts).
//
//   WemoKit      the engine: discovery, device protocol, registry, backups
//   wemoctl      a small command-line tool for testing the engine live
//   WemoManagerApp  the SwiftUI app; scripts/build-app.sh bundles it as "Wemo Manager.app"
import PackageDescription

let package = Package(
    name: "WemoManager",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "WemoKit", targets: ["WemoKit"]),
        .executable(name: "wemoctl", targets: ["wemoctl"]),
        .executable(name: "WemoManager", targets: ["WemoManagerApp"]),
    ],
    targets: [
        .target(name: "WemoKit"),
        .executableTarget(name: "wemoctl", dependencies: ["WemoKit"]),
        .executableTarget(name: "WemoManagerApp", dependencies: ["WemoKit"]),
        .testTarget(
            name: "WemoKitTests",
            dependencies: ["WemoKit"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
