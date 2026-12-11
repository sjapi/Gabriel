import Darwin
import Foundation

// Process load, statistics and one measured run. Same method as the 2026-12-07 benchmark:
// CPU is getrusage of the whole process, memory the peak phys_footprint (sampled every 5 ms)
// above the footprint just before the run.

enum Load {
    static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(usage.ru_utime) + s(usage.ru_stime)
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    static func threads() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return 0 }
        for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[i]) }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(Int(count) * MemoryLayout<thread_t>.size))
        return Int(count)
    }

    /// Context switches of the whole process (voluntary + involuntary): a proxy for thread hops.
    static func contextSwitches() -> Int {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return usage.ru_nvcsw + usage.ru_nivcsw
    }
}

/// Samples memory and threads every 5 ms while a run goes on.
final class Sampler: @unchecked Sendable {
    private let lock = NSLock()
    private var running = true
    private var peakMB = 0.0
    private var peakThreads = 0
    private let done = DispatchSemaphore(value: 0)

    func start() {
        let t = Thread { [self] in
            while true {
                let mb = Load.footprintMB(), th = Load.threads()
                lock.lock()
                peakMB = max(peakMB, mb)
                peakThreads = max(peakThreads, th)
                let go = running
                lock.unlock()
                if !go { break }
                usleep(5_000)
            }
            done.signal()
        }
        t.start()
    }

    func stop() -> (mb: Double, threads: Int) {
        lock.withLock { running = false }
        done.wait()
        return lock.withLock { (peakMB, peakThreads) }
    }
}

func percentile(_ values: [Double], _ p: Double) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
}

func ms(since t0: ContinuousClock.Instant) -> Double { (ContinuousClock.now - t0) / .milliseconds(1) }

/// Everything measured for one client in one scenario.
struct Stats {
    var runWall: [Double] = []      // ms per successful run
    var runCPU: [Double] = []       // ms of process CPU per successful run
    var cpuPerRequest: [Double] = [] // µs of process CPU per request
    var switches: [Double] = []     // context switches per request
    var samples: [Double] = []      // ms per request, where a run has several in a row
    var memDelta: [Double] = []     // MB above the footprint before the run
    var rates: [Double] = []        // MB/s for downloads
    var peakThreads = 0
    var bytes = 0
    var protocols: [String: Int] = [:]
    var errors = 0
    var failedRuns = 0
    var firstError: String?
    var runs = 0

    mutating func fail(_ error: Error) {
        errors += 1
        if firstError == nil { firstError = String(String(describing: error).prefix(160)) }
    }

    mutating func record(_ reply: Reply) {
        bytes += reply.bytes
        protocols[reply.proto, default: 0] += 1
    }

    func line(label: String, client: String) -> String {
        func f(_ v: Double?, _ d: Int = 1) -> String { v.map { String(format: "%.\(d)f", $0) } ?? "-" }
        let protos = protocols.sorted { $0.value > $1.value }.map { "\($0.key) x\($0.value)" }.joined(separator: ", ")
        var s = "BENCH \(label) | \(client) | wall p50 \(f(percentile(runWall, 0.5), 2)) p95 \(f(percentile(runWall, 0.95), 2)) ms"
        if !samples.isEmpty {
            s += " | each p50 \(f(percentile(samples, 0.5), 3)) p95 \(f(percentile(samples, 0.95), 3))"
            s += " p99 \(f(percentile(samples, 0.99), 3)) max \(f(samples.max(), 3)) ms (n \(samples.count))"
        }
        s += " | cpu p50 \(f(percentile(runCPU, 0.5), 2)) ms, \(f(percentile(cpuPerRequest, 0.5), 0)) us/req"
        s += " | csw/req \(f(percentile(switches, 0.5), 1))"
        if !rates.isEmpty { s += " | rate p50 \(f(percentile(rates, 0.5), 0)) MB/s" }
        s += " | mem p50 +\(f(percentile(memDelta, 0.5))) max +\(f(memDelta.max())) MB | threads \(peakThreads)"
        s += " | \(protos) | errors \(errors), failed \(failedRuns)/\(runs)"
        if let firstError { s += " | first error: \(firstError)" }
        return s
    }
}

struct Measurement {
    var ok: Bool
    var wall: Double
    var cpu: Double
    var switches: Int
    var memDelta: Double
    var threads: Int
}

func measureRun(_ body: () async -> Bool) async -> Measurement {
    let baseline = Load.footprintMB()
    let sampler = Sampler()
    sampler.start()
    let csw0 = Load.contextSwitches()
    let cpu0 = Load.cpuSeconds()
    let t0 = ContinuousClock.now
    let ok = await body()
    let wall = ms(since: t0)
    let cpu = (Load.cpuSeconds() - cpu0) * 1000
    let csw = Load.contextSwitches() - csw0
    let peak = sampler.stop()
    return Measurement(ok: ok, wall: wall, cpu: cpu, switches: csw, memDelta: max(0, peak.mb - baseline), threads: peak.threads)
}

extension Stats {
    mutating func add(_ m: Measurement, requests: Int, bytesPerRequest: Int?) {
        runs += 1
        memDelta.append(m.memDelta)
        peakThreads = max(peakThreads, m.threads)
        guard m.ok else { failedRuns += 1; return }
        runWall.append(m.wall)
        runCPU.append(m.cpu)
        cpuPerRequest.append(m.cpu * 1000 / Double(requests))
        switches.append(Double(m.switches) / Double(requests))
        if let bytesPerRequest, bytesPerRequest > 100_000 {
            rates.append(Double(bytesPerRequest * requests) / 1_048_576 / (m.wall / 1000))
        }
    }
}
