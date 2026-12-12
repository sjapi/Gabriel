// swift-tools-version: 6.0
// Gabriel against URLSession: latency, throughput, CPU and memory, interleaved in one process.
// macOS: swift run -c release gabriel-perf local|remote. Simulator: xcodebuild test -scheme
// GabrielPerf-Package with TEST_RUNNER_PERF_PART. Phone: the same with Host/PerfHost.xcodeproj,
// as server/start.sh shows. Local server: server/start.sh (with the Mac's LAN IP for a phone).
import Foundation
import PackageDescription

/// SwiftPM names a path dependency after its folder: Gabriel in a clone, something else in a worktree.
let gabriel = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardized.lastPathComponent

let package = Package(
    name: "GabrielPerf",
    platforms: [.iOS(.v17), .macOS(.v14)],
    // an app's test target can run the harness too: `await Runner().fromEnvironment()`
    products: [.library(name: "PerfKit", targets: ["PerfKit"])],
    dependencies: [.package(path: "../..")],
    targets: [
        .target(name: "PerfKit", dependencies: [.product(name: "GabrielNet", package: gabriel)]),
        .executableTarget(name: "gabriel-perf", dependencies: ["PerfKit"]),
        .testTarget(name: "PerfTests", dependencies: ["PerfKit"]),
    ]
)
