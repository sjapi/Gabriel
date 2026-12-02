// swift-tools-version: 6.2
import PackageDescription

// curl and OpenSSL are built from Vendor/ by scripts/build-deps.sh.
let package = Package(
    name: "CUINet",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "CUINet", targets: ["CUINet"]),
        .library(name: "CUINetKit", targets: ["CUINetKit"]),
    ],
    targets: [
        .binaryTarget(name: "CCurl", path: "Artifacts/CCurl.xcframework"),
        .binaryTarget(name: "COpenSSL", path: "Artifacts/COpenSSL.xcframework"),
        // C API: one network thread driving libcurl's multi interface.
        .target(
            name: "CUINet",
            dependencies: ["CCurl", "COpenSSL"],
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
            ]
        ),
        // Swift async/await layer over the C API.
        .target(name: "CUINetKit", dependencies: ["CUINet"]),
        // In-process HTTP/HTTPS server used only by the tests.
        .target(name: "CUINetTestSupport", dependencies: ["COpenSSL"], path: "Tests/CUINetTestSupport",
                linkerSettings: [.linkedLibrary("z")]),
        .testTarget(name: "CUINetTests", dependencies: ["CUINet", "CUINetTestSupport"], resources: [.copy("Resources")]),
        .testTarget(name: "CUINetKitTests", dependencies: ["CUINetKit", "CUINetTestSupport"]),
    ],
    cLanguageStandard: .c11
)
