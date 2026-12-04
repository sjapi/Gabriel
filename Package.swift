// swift-tools-version: 6.2
import PackageDescription

// curl, OpenSSL and nghttp2 are built from Vendor/ by scripts/build-deps.sh.
let package = Package(
    name: "Gabriel",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "CGabriel", targets: ["CGabriel"]),
        .library(name: "GabrielNet", targets: ["GabrielNet"]),
    ],
    targets: [
        .binaryTarget(name: "CCurl", path: "Artifacts/CCurl.xcframework"),
        .binaryTarget(name: "COpenSSL", path: "Artifacts/COpenSSL.xcframework"),
        .binaryTarget(name: "CNghttp2", path: "Artifacts/CNghttp2.xcframework"),
        // C API: one network thread driving libcurl's multi interface.
        .target(
            name: "CGabriel",
            dependencies: ["CCurl", "COpenSSL", "CNghttp2"],
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
            ]
        ),
        // Swift async/await layer over the C API.
        .target(name: "GabrielNet", dependencies: ["CGabriel"]),
        // In-process HTTP/HTTPS (and HTTP/2) server used only by the tests.
        .target(name: "GabrielTestSupport", dependencies: ["COpenSSL", "CNghttp2"], path: "Tests/GabrielTestSupport",
                linkerSettings: [.linkedLibrary("z")]),
        .testTarget(name: "CGabrielTests", dependencies: ["CGabriel", "GabrielNet", "GabrielTestSupport"], resources: [.copy("Fixtures")]),
        .testTarget(name: "GabrielNetTests", dependencies: ["GabrielNet", "GabrielTestSupport"]),
    ],
    cLanguageStandard: .c11
)
