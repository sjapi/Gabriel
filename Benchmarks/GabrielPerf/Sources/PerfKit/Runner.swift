import Foundation
import GabrielNet

/// One measured shape against one URL.
struct Scenario {
    enum Kind {
        case cold               // a new client per request: TCP/QUIC + TLS every time
        case sequential(Int)    // one warmed client, requests one after another
        case parallel(Int)      // one warmed client, all requests at once
    }
    var label: String
    var kind: Kind
    var url: URL
    var warmup: URL?
    var iterations: Int
    var pause: Double = 0
    var bytesPerRequest: Int? = nil

    var requests: Int {
        switch kind {
        case .cold: 1
        case .sequential(let n), .parallel(let n): n
        }
    }
}

/// Runs scenarios with every client, interleaved: each iteration runs each client once on a new
/// client, and the client that goes first rotates. Prints one `BENCH` line per client and scenario.
public final class Runner {
    let env = ProcessInfo.processInfo.environment
    var output: (String) -> Void

    public init(output: @escaping (String) -> Void = { print($0); fflush(stdout) }) { self.output = output }

    private func scaled(_ n: Int) -> Int { max(1, Int((Double(n) * (Double(env["PERF_SCALE"] ?? "") ?? 1)).rounded())) }

    private func wanted(_ group: String) -> Bool {
        guard let only = env["PERF_ONLY"] else { return true }
        // "h1 warm" selects the h1 group and, inside it, only the warm scenario
        return only.split(separator: ",").contains { group.contains($0) || $0.hasPrefix(group + " ") }
    }

    private func clients(_ names: [String]) -> [String] {
        guard let only = env["PERF_CLIENTS"] else { return names }
        let allowed = only.split(separator: ",").map(String.init)
        return names.filter { allowed.contains($0) }
    }

    private func run(_ scenario: Scenario, _ name: String, into stats: inout Stats) async {
        let client = makeClient(name)
        defer { client.close() }
        if case .cold = scenario.kind {} else if let warmup = scenario.warmup {
            do { _ = try await client.send(warmup) } catch {
                stats.runs += 1; stats.failedRuns += 1; stats.fail(error)
                return
            }
        }
        var local = stats
        let m = await measureRun {
            switch scenario.kind {
            case .cold:
                do { local.record(try await client.send(scenario.url)); return true }
                catch { local.fail(error); return false }
            case .sequential(let count):
                var ok = true
                for _ in 0..<count {
                    let t0 = ContinuousClock.now
                    do { local.record(try await client.send(scenario.url)); local.samples.append(ms(since: t0)) }
                    catch { local.fail(error); ok = false }
                }
                return ok
            case .parallel(let count):
                let url = scenario.url
                let results = await withTaskGroup(of: Result<Reply, Error>.self) { group in
                    for _ in 0..<count {
                        group.addTask { do { return .success(try await client.send(url)) } catch { return .failure(error) } }
                    }
                    var all: [Result<Reply, Error>] = []
                    for await r in group { all.append(r) }
                    return all
                }
                var ok = true
                for r in results {
                    switch r {
                    case .success(let reply): local.record(reply)
                    case .failure(let error): local.fail(error); ok = false
                    }
                }
                return ok
            }
        }
        local.add(m, requests: scenario.requests, bytesPerRequest: scenario.bytesPerRequest)
        stats = local
    }

    private func compare(_ scenario: Scenario, _ names: [String]) async {
        let names = clients(names)
        guard !names.isEmpty else { return }
        var results = Dictionary(uniqueKeysWithValues: names.map { ($0, Stats()) })
        for i in 0..<scaled(scenario.iterations) {
            let k = i % names.count
            for name in names[k...] + names[..<k] {
                await run(scenario, name, into: &results[name]!)
                if scenario.pause > 0 { try? await Task.sleep(for: .seconds(scenario.pause)) }
            }
        }
        for name in names { output(results[name]!.line(label: scenario.label, client: name)) }
    }

    /// One untimed request per client and URL: loading frameworks and OpenSSL init are not timed.
    private func warmUp(_ urls: [URL], _ names: [String]) async {
        for name in clients(names) {
            let client = makeClient(name)
            for url in urls { _ = try? await client.send(url) }
            client.close()
        }
    }

    private func header() {
        output("BENCH env | \(Gabriel.version) | thermal \(ProcessInfo.processInfo.thermalState.rawValue) | " +
               "\(ProcessInfo.processInfo.operatingSystemVersionString) | cpus \(ProcessInfo.processInfo.activeProcessorCount)")
    }

    // MARK: Parts

    /// Local Caddy server: plain HTTP/1.1 on PERF_H1, and TLS with h1/h2/h3 on PERF_TLS.
    public func local() async {
        header()
        let h1 = env["PERF_H1"] ?? "http://127.0.0.1:8080"
        let tls = env["PERF_TLS"] ?? "https://127.0.0.1:8443"
        let groups: [(String, String, [String])] = [
            ("h1", h1, ["Gabriel", "URLSession"]),
            ("h2", tls, ["Gabriel", "URLSession"]),
            ("h3", tls, ["Gabriel h3", "URLSession h3"]),
        ]
        for (group, base, names) in groups where wanted(group) {
            let small = URL(string: "\(base)/small.json")!
            let mb4 = URL(string: "\(base)/4m.bin")!
            let mb64 = URL(string: "\(base)/64m.bin")!
            await warmUp([small], names)
            if wanted("\(group) cold") {
                await compare(Scenario(label: "local \(group) small cold x1", kind: .cold, url: small, iterations: 30), names)
            }
            if wanted("\(group) warm") {
                await compare(Scenario(label: "local \(group) small warm x200", kind: .sequential(200), url: small, warmup: small, iterations: 10), names)
            }
            if wanted("\(group) parallel") {
                await compare(Scenario(label: "local \(group) small parallel x100", kind: .parallel(100), url: small, warmup: small, iterations: 10), names)
            }
            if wanted("\(group) 4mb") {
                await compare(Scenario(label: "local \(group) 4MB warm x10", kind: .sequential(10), url: mb4, warmup: small,
                                       iterations: 8, bytesPerRequest: 4 << 20), names)
            }
            if wanted("\(group) 64mb") {
                await compare(Scenario(label: "local \(group) 64MB x1", kind: .sequential(1), url: mb64, warmup: small,
                                       iterations: 6, bytesPerRequest: 64 << 20), names)
            }
        }
        output("BENCH thermal after \(ProcessInfo.processInfo.thermalState.rawValue)")
    }

    /// Public hosts that serve h2 and h3, with pauses. About 150 requests per host and client.
    public func remote() async {
        header()
        let names = ["Gabriel", "Gabriel h3", "URLSession", "URLSession h3"]
        let hosts: [(String, URL)] = [
            ("cloudflare trace", URL(string: "https://www.cloudflare.com/cdn-cgi/trace")!),
            ("dogechain balance", URL(string: "https://dogechain.com/api/v1/address/balance/DH5yaieqoZN36fDVciNyRueRGvGLR3mr7L")!),
        ]
        let wantedHosts = hosts.filter { wanted($0.0) }
        await warmUp(wantedHosts.map(\.1), names)
        for (host, url) in wantedHosts {
            await compare(Scenario(label: "remote \(host) cold x1", kind: .cold, url: url, iterations: 12, pause: 0.3), names)
            await compare(Scenario(label: "remote \(host) warm x10", kind: .sequential(10), url: url, warmup: url, iterations: 6, pause: 0.3), names)
            await compare(Scenario(label: "remote \(host) parallel x20", kind: .parallel(20), url: url, warmup: url, iterations: 4, pause: 1), names)
        }
        if wanted("download") {
            let big = URL(string: "https://speed.cloudflare.com/__down?bytes=10000000")!
            let tiny = URL(string: "https://speed.cloudflare.com/__down?bytes=100")!
            await compare(Scenario(label: "remote cloudflare 10 MB x1", kind: .sequential(1), url: big, warmup: tiny,
                                   iterations: 5, pause: 1, bytesPerRequest: 10_000_000), names)
        }
        output("BENCH thermal after \(ProcessInfo.processInfo.thermalState.rawValue)")
    }

    /// For profiling: one client sends requests to `url` for `seconds`, `width` at a time.
    public func loop(client name: String, url: URL, seconds: Double, width: Int) async {
        let client = makeClient(name)
        defer { client.close() }
        _ = try? await client.send(url)
        let end = ContinuousClock.now + .seconds(seconds)
        var count = 0, failures = 0
        let cpu0 = Load.cpuSeconds(), t0 = ContinuousClock.now
        while ContinuousClock.now < end {
            let ok = await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<width { group.addTask { (try? await client.send(url)) != nil } }
                var n = 0
                for await r in group where r { n += 1 }
                return n
            }
            count += ok
            failures += width - ok
        }
        let wall = ms(since: t0), cpu = (Load.cpuSeconds() - cpu0) * 1000
        output(String(format: "BENCH loop %@ %@ | %d requests, %d failed | %.1f us wall/req | %.1f us cpu/req",
                      name, url.absoluteString, count, failures, wall * 1000 / Double(max(count, 1)), cpu * 1000 / Double(max(count, 1))))
    }

    /// Runs the part named by PERF_PART (local, remote), as the simulator test does.
    public func fromEnvironment() async {
        switch env["PERF_PART"] ?? "local" {
        case "remote": await remote()
        case "all": await local(); await remote()
        default: await local()
        }
    }
}
