// swift-tools-version: 6.2
import Foundation
import PackageDescription

// curl, OpenSSL and nghttp2 come as prebuilt xcframeworks attached to the
// GitHub release (scripts/release.sh builds them and writes these lines).
// A checkout with Artifacts/ (scripts/build-deps.sh) uses those instead;
// GABRIEL_LOCAL_DEPS=1 or =0 forces one or the other.
let depsVersion = "0.1.0"
let depsChecksums = [
    "CCurl": "0000000000000000000000000000000000000000000000000000000000000000",
    "COpenSSL": "0000000000000000000000000000000000000000000000000000000000000000",
    "CNghttp2": "0000000000000000000000000000000000000000000000000000000000000000",
]
let localDeps = switch ProcessInfo.processInfo.environment["GABRIEL_LOCAL_DEPS"] {
case "1": true
case "0": false
default: FileManager.default.fileExists(atPath: Context.packageDirectory + "/Artifacts")
}

func dependency(_ name: String) -> Target {
    localDeps
        ? .binaryTarget(name: name, path: "Artifacts/\(name).xcframework")
        : .binaryTarget(
            name: name,
            url: "https://github.com/sjapi/Gabriel/releases/download/\(depsVersion)/\(name).xcframework.zip",
            checksum: depsChecksums[name]!
        )
}

let package = Package(
    name: "Gabriel",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "CGabriel", targets: ["CGabriel"]),
        .library(name: "GabrielNet", targets: ["GabrielNet"]),
    ],
    targets: [
        dependency("CCurl"),
        dependency("COpenSSL"),
        dependency("CNghttp2"),
        // C API: one network thread driving libcurl's multi interface.
        .target(
            name: "CGabriel",
            dependencies: ["CCurl", "COpenSSL", "CNghttp2"],
            // privacy manifest for the C code and the libraries it links, so it
            // reaches the app with either product
            resources: [.copy("PrivacyInfo.xcprivacy")],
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
