// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "simulator-relay-iwatch",
    platforms: [.macOS(.v14), .iOS(.v17), .watchOS(.v10)],
    products: [
        .library(name: "WatchSessionKit", targets: ["WatchSessionKit"]),
        .library(name: "SimulatorWatchRelay", targets: ["SimulatorWatchRelay"]),
        .executable(name: "sim-relay", targets: ["SimRelayCLI"]),
    ],
    targets: [
        .target(name: "SimRelayWire"),
        .target(name: "SimRelayCore", dependencies: ["SimRelayWire"]),
        .target(name: "SimRelayWeb", dependencies: ["SimRelayCore"]),
        .executableTarget(name: "SimRelayCLI", dependencies: ["SimRelayWire", "SimRelayCore", "SimRelayWeb"]),
        .target(name: "WatchSessionKit"),
        .target(name: "SimulatorWatchRelay", dependencies: ["WatchSessionKit", "SimRelayWire"]),
        .testTarget(name: "SimRelayCoreTests", dependencies: ["SimRelayWire", "SimRelayCore", "SimRelayWeb"]),
    ],
    swiftLanguageModes: [.v5]
)
