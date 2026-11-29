// swift-tools-version:5.9
// SPDX-License-Identifier: GPL-3.0-or-later
import PackageDescription

let package = Package(
    name: "DPS150",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        // what the iPad/iPhone app links: API models and the client, no serial code
        .library(name: "DPSBridgeKit", targets: ["DPSBridgeKit"]),
        // protocol, engine and the device emulator, for tools built outside this package
        .library(name: "DPS150Kit", targets: ["DPS150Kit"]),
    ],
    targets: [
        .target(name: "DPSBridgeKit"),
        .target(name: "DPS150Kit", dependencies: ["DPSBridgeKit"]),
        .executableTarget(name: "DPS150Control", dependencies: ["DPS150Kit"]),
        .testTarget(name: "DPS150KitTests", dependencies: ["DPS150Kit"]),
        .testTarget(name: "BridgeTests", dependencies: ["DPS150Kit", "DPSBridgeKit"]),
    ]
)
