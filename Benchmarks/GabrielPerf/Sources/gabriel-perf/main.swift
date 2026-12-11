import Foundation
import PerfKit

// gabriel-perf local | remote                         (settings from PERF_* variables)
// gabriel-perf loop <client> <url> <seconds> [width]   (for profiling)
let args = CommandLine.arguments.dropFirst()
let runner = Runner()
switch args.first {
case "loop":
    let a = Array(args)
    await runner.loop(client: a[1], url: URL(string: a[2])!, seconds: Double(a[3])!, width: a.count > 4 ? Int(a[4])! : 1)
case "remote":
    await runner.remote()
default:
    await runner.local()
}
