// swift-tools-version: 6.2
import Foundation
import PackageDescription

// curl, OpenSSL, nghttp2, ngtcp2 and nghttp3 come as prebuilt xcframeworks
// attached to the GitHub release (scripts/release.sh builds them and writes these lines).
// A checkout with Artifacts/ (scripts/build-deps.sh) uses those instead;
// GABRIEL_LOCAL_DEPS=1 or =0 forces one or the other.
let depsVersion = "0.3.0"
let depsChecksums = [
    "CCurlNoHTTP3": "89dcd1a70ee759ddc08e27af44d7f6a4e366156ad3b577166211b87727d3d04d",
    "CCurl": "8019c89f51c1fdaf337dac473be3bff3b58ce7d366342c87523098f4059d4887",
    "COpenSSL": "920e70e6bf08d0c873ff859064d2ba5ac2fd1557afc3d86f849d1cc23dc21fd4",
    "CNghttp2": "2f936ac51cfaa0fac8d8970659b8db9b41bcaeaec7c5c744727de4d9330b6ee2",
    "CNgtcp2": "a0b7127d276aed752cfe1ce158fe2312915b938f99c40ce69eaab39af2e55c4e",
    "CNghttp3": "bc4b5e3f7476e4ed340ee502db2ce32d2005ec11d8864d34b23de6a4ff188575",
]
let localDeps = switch ProcessInfo.processInfo.environment["GABRIEL_LOCAL_DEPS"] {
case "1": true
case "0": false
default: FileManager.default.fileExists(atPath: Context.packageDirectory + "/Artifacts")
}
// HTTP/3 (QUIC) libraries: in Artifacts/, and in the releases that have their zips
// (0.1.0 has none: its curl has no HTTP/3, and .http3 then uses HTTP/2; 0.2.0 has them)
let quicDeps = ["CNgtcp2", "CNghttp3"].filter { localDeps || depsChecksums[$0] != nil }
// The trait NoHTTP3 swaps curl for one built without ngtcp2 and nghttp3: the app is
// about 0.36 MB smaller and .http3 uses HTTP/2. The default trait HTTP3 keeps them.
// When both are on (two packages in one app ask differently), both archives are
// passed to the linker; it takes curl from one of them and never loads the other.
let noHTTP3Curl = localDeps || depsChecksums["CCurlNoHTTP3"] != nil
let http3: TargetDependencyCondition? = noHTTP3Curl ? .when(traits: ["HTTP3"]) : nil
let quicTargets: [Target.Dependency] = quicDeps.map { .target(name: $0, condition: http3) }

func dependency(_ name: String) -> Target {
    localDeps
        ? .binaryTarget(name: name, path: "Artifacts/\(name).xcframework")
        : .binaryTarget(
            name: name,
            url: "https://github.com/sjapi/Gabriel/releases/download/\(depsVersion)/\(name).xcframework.zip",
            checksum: depsChecksums[name]!
        )
}

let binaries = (["CCurl", "COpenSSL", "CNghttp2"] + quicDeps + (noHTTP3Curl ? ["CCurlNoHTTP3"] : [])).map(dependency)
let curlDeps: [Target.Dependency] = [.target(name: "CCurl", condition: http3), "COpenSSL", "CNghttp2"] + quicTargets
    + (noHTTP3Curl ? [.target(name: "CCurlNoHTTP3", condition: .when(traits: ["NoHTTP3"]))] : [])
// With neither trait on no curl is linked, and curl.h would come from the SDK: gabriel.c
// stops with a clear #error unless GAB_CURL is defined.
let curlDefine: BuildSettingCondition? = noHTTP3Curl ? .when(traits: ["HTTP3", "NoHTTP3"]) : nil
let testServerDeps: [Target.Dependency] = ["COpenSSL", "CNghttp2"] + quicTargets

let package = Package(
    name: "Gabriel",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "CGabriel", targets: ["CGabriel"]),
        .library(name: "GabrielNet", targets: ["GabrielNet"]),
    ],
    traits: [
        .trait(name: "HTTP3", description: "HTTP/3 over QUIC (ngtcp2 and nghttp3). On by default."),
        .trait(name: "NoHTTP3", description: "A curl without HTTP/3, about 0.36 MB smaller; .http3 uses HTTP/2."),
        .default(enabledTraits: ["HTTP3"]),
    ],
    targets: binaries + [
        // C API: one network thread driving libcurl's multi interface.
        .target(
            name: "CGabriel",
            dependencies: curlDeps,
            // privacy manifest for the C code and the libraries it links, so it
            // reaches the app with either product
            resources: [.copy("PrivacyInfo.xcprivacy")],
            cSettings: [.define("GAB_CURL", curlDefine)],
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
