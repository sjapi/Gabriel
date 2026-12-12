import PerfKit
import XCTest

/// The same run as PerfTests, inside an app: a phone cannot run a package's tests without a host app.
final class GabrielPerfTests: XCTestCase {
    func testPerf() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PERF_PART"] != nil, "set TEST_RUNNER_PERF_PART")
        await Runner().fromEnvironment()
    }
}
