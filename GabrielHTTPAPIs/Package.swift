// swift-tools-version: 6.4
// Gabriel as a client of the proposed Swift HTTP API (github.com/apple/swift-http-api-proposal):
// `GabrielHTTPClient` conforms to its `HTTPClient` protocol. A package of its own, so that the
// proposal (Swift 6.4, unreleased) stays out of Gabriel's own manifest. See NOTES.md.
import Foundation
import PackageDescription

/// SwiftPM names a path dependency after its folder: Gabriel in a clone, something else in a worktree.
let gabriel = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("..").standardized.lastPathComponent

let settings: [SwiftSetting] = [
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("MemberImportVisibility"),
]

let package = Package(
    name: "GabrielHTTPAPIs",
    // as the proposal's; its API itself needs macOS and iOS 27
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [.library(name: "GabrielHTTPAPIs", targets: ["GabrielHTTPAPIs"])],
    dependencies: [
        .package(path: ".."),
        // the proposal has no releases yet: a pinned commit
        .package(url: "https://github.com/apple/swift-http-api-proposal.git",
                 revision: "70a67002678356827b0e82e086043a833dcd6e7e"),
    ],
    targets: [
        .target(
            name: "GabrielHTTPAPIs",
            dependencies: [
                .product(name: "CGabriel", package: gabriel),
                .product(name: "GabrielNet", package: gabriel),
                .product(name: "HTTPAPIs", package: "swift-http-api-proposal"),
                .product(name: "NetworkTypes", package: "swift-http-api-proposal"),
            ],
            swiftSettings: settings
        ),
        .testTarget(
            name: "GabrielHTTPAPIsTests",
            dependencies: [
                "GabrielHTTPAPIs",
                .product(name: "HTTPClientConformance", package: "swift-http-api-proposal"),
            ],
            swiftSettings: settings
        ),
    ]
)
