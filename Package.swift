// swift-tools-version: 6.2
import Foundation
import PackageDescription

// curl, OpenSSL, nghttp2, ngtcp2 and nghttp3 come as prebuilt xcframeworks
// attached to the GitHub release (scripts/release.sh builds them and writes these lines).
// A checkout with Artifacts/ (scripts/build-deps.sh) uses those instead;
// GABRIEL_LOCAL_DEPS=1 or =0 forces one or the other.
let depsVersion = "0.2.0"
let depsChecksums = [
    "CCurl": "2fe05bf4dff3a5b6023f80881a9575cd4e4884cb2cb149e192a9deb286389b51",
    "COpenSSL": "435934c81cdffedce3cf5e34ed3bd5791fa0613a4f9f1a9515825e8a2afa6ea2",
    "CNghttp2": "63df4e27b910509e1d4592bb74b341dcbabdcf2a3e5c5c597152b2c3356ced84",
    "CNgtcp2": "402c9e7e979d6fa27ec32a60cad56999b580a7f7252c8a7eae3955670c821ee3",
    "CNghttp3": "f0fc21f7deb02136093afe428118c9446e1eb1462b6ec47ed42c882c090753b1",
]
let localDeps = switch ProcessInfo.processInfo.environment["GABRIEL_LOCAL_DEPS"] {
case "1": true
case "0": false
default: FileManager.default.fileExists(atPath: Context.packageDirectory + "/Artifacts")
}
// HTTP/3 (QUIC) libraries: in Artifacts/, and in the releases that have their zips
// (0.1.0 has none: its curl has no HTTP/3, and .http3 then uses HTTP/2; 0.2.0 has them)
let quicDeps = ["CNgtcp2", "CNghttp3"].filter { localDeps || depsChecksums[$0] != nil }
let quicTargets: [Target.Dependency] = quicDeps.map { .target(name: $0) }

func dependency(_ name: String) -> Target {
    localDeps
        ? .binaryTarget(name: name, path: "Artifacts/\(name).xcframework")
        : .binaryTarget(
            name: name,
            url: "https://github.com/sjapi/Gabriel/releases/download/\(depsVersion)/\(name).xcframework.zip",
            checksum: depsChecksums[name]!
        )
}

let binaries = (["CCurl", "COpenSSL", "CNghttp2"] + quicDeps).map(dependency)
let curlDeps: [Target.Dependency] = ["CCurl", "COpenSSL", "CNghttp2"] + quicTargets
let testServerDeps: [Target.Dependency] = ["COpenSSL", "CNghttp2"] + quicTargets

let package = Package(
    name: "Gabriel",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "CGabriel", targets: ["CGabriel"]),
        .library(name: "GabrielNet", targets: ["GabrielNet"]),
    ],
    targets: binaries + [
        // C API: one network thread driving libcurl's multi interface.
        .target(
            name: "CGabriel",
            dependencies: curlDeps,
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
        // In-process HTTP/HTTPS (HTTP/2, HTTP/3) server used only by the tests.
        .target(name: "GabrielTestSupport",
                dependencies: testServerDeps,
                path: "Tests/GabrielTestSupport",
                linkerSettings: [.linkedLibrary("z")]),
        .testTarget(name: "CGabrielTests", dependencies: ["CGabriel", "GabrielNet", "GabrielTestSupport"], resources: [.copy("Fixtures")]),
        .testTarget(name: "GabrielNetTests", dependencies: ["GabrielNet", "GabrielTestSupport"]),
    ],
    cLanguageStandard: .c11
)
