import PerfKit
import XCTest

/// Runs in the iOS simulator: `xcodebuild test` with TEST_RUNNER_PERF_PART=local or remote, and for local
/// the TEST_RUNNER_ variables that server/start.sh prints. On a phone use Host/PerfHost.xcodeproj.
final class PerfTests: XCTestCase {
    func testPerf() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PERF_PART"] != nil, "set TEST_RUNNER_PERF_PART")
        await Runner().fromEnvironment()
    }
}
