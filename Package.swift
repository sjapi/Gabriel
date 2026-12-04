// swift-tools-version: 6.2
import PackageDescription

// curl and OpenSSL are built from Vendor/ by scripts/build-deps.sh.
let package = Package(
    name: "CMobNet",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "CMobNet", targets: ["CMobNet"]),
        .library(name: "CMobNetKit", targets: ["CMobNetKit"]),
    ],
    targets: [
        .binaryTarget(name: "CCurl", path: "Artifacts/CCurl.xcframework"),
        .binaryTarget(name: "COpenSSL", path: "Artifacts/COpenSSL.xcframework"),
        // C API: one network thread driving libcurl's multi interface.
        .target(
            name: "CMobNet",
            dependencies: ["CCurl", "COpenSSL"],
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
            ]
        ),
        // Swift async/await layer over the C API.
        .target(name: "CMobNetKit", dependencies: ["CMobNet"]),
        // In-process HTTP/HTTPS server used only by the tests.
        .target(name: "CMobNetTestSupport", dependencies: ["COpenSSL"], path: "Tests/CMobNetTestSupport",
                linkerSettings: [.linkedLibrary("z")]),
        .testTarget(name: "CMobNetTests", dependencies: ["CMobNet", "CMobNetTestSupport"], resources: [.copy("Fixtures")]),
        .testTarget(name: "CMobNetKitTests", dependencies: ["CMobNetKit", "CMobNetTestSupport"]),
    ],
    cLanguageStandard: .c11
)
