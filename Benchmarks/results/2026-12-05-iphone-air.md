# 2026-12-05: Gabriel vs URLSession, first run

Gabriel `5ccbd1d` (curl 8.23.0, OpenSSL 4.1.1, HTTP/1.1 only) against URLSession,
inside the same test process, Release build.

Environment:

- Phone: iPhone Air, iOS 26.5.1, Wi-Fi
- Simulator: iPhone 17 (iOS 26.2 SDK) on a MacBook Air M4, macOS 26.0.1, Xcode 26.3
- URLSession: ephemeral configuration, no cache, 6 connections per host (Gabriel's default)

p50 / p90 over all runs. CPU is user + system time of the whole process during a run.
Memory is the peak `phys_footprint` above the level before the scenario.

## Remote API, iPhone Air

`GET https://dogechain.com/api/v1/address/balance/<address>` (96 bytes of JSON) through Cloudflare.
URLSession negotiated **HTTP/3 (QUIC)**; Gabriel used **HTTP/1.1**.

| Scenario | Wall, Gabriel | Wall, URLSession | CPU, Gabriel | CPU, URLSession | Threads peak G / U | Memory peak G / U |
|---|---|---|---|---|---|---|
| Cold: new client per request (DNS, connect, TLS), 15 runs | 175 / 195 ms | **133 / 151 ms** | **8.4 ms** | 13.6 ms | 17 / 12 | +3.1 / +3.1 MB |
| Warm: 10 requests in a row on one client, 8 runs | **705 / 807 ms** | 766 / 822 ms | **29.2 ms** | 44.8 ms | 20 / 17 | +6.1 / +6.0 MB |
| Parallel: 20 requests at once, 8 runs | 355 / 380 ms | **157 / 259 ms** | 42.6 ms | **38.8 ms** | 28 / 15 | +0.8 / +0.6 MB |

Thermal state went from nominal (0) to fair (1) during the run, equally for both: the
client that goes first alternates on every run.

## Local server, simulator

Plain HTTP/1.1 server on the Mac (`127.0.0.1`), so both clients use the same protocol
and the network adds almost nothing: this measures the cost of the client itself.

| Scenario | Wall, Gabriel | Wall, URLSession | CPU, Gabriel | CPU, URLSession | Threads peak G / U | Memory peak G / U |
|---|---|---|---|---|---|---|
| 200 small requests in a row, 6 runs | **54 / 90 ms** | 260 / 394 ms | **21.5 ms** | 218.7 ms | 13 / 11 | +0.7 / +0.7 MB |
| 100 small requests at once, 6 runs | **12 / 14 ms** | 94 / 138 ms | **11.4 ms** | 98.9 ms | 26 / 19 | +3.2 / +3.1 MB |
| 10 x 4 MB in a row, 6 runs | **31 / 38 ms** | 49 / 60 ms | **21.4 ms** | 45.1 ms | 21 / 19 | **+4.2** / +8.3 MB |

## App size

DogecoinExplorer, Release build for iOS devices, before and after moving to Gabriel:

| | URLSession | Gabriel |
|---|---|---|
| .app | 1.1 MB | 6.7 MB |
| executable | 0.7 MB | 6.3 MB (+5.6 MB: curl and OpenSSL are linked statically) |

## What it means

- Over the internet the protocol matters more than the client. HTTP/3 sets up a
  connection faster than TCP + TLS (cold requests) and sends parallel requests over one
  connection, while Gabriel opens up to 6 HTTP/1.1 connections. HTTP/2 (and later HTTP/3)
  is the most useful next step.
- Warm requests are bound by the server round trip (about 70 ms) for both; Gabriel uses
  about a third less CPU.
- With the same protocol Gabriel is 2 to 8 times faster and uses 2 to 10 times less CPU.
  This part ran in the simulator, where URLSession's stack may behave differently from a
  phone, so the real gap on a device is likely smaller.
- Gabriel uses a few more threads: one network thread per client plus the async bridge.

Not measured: energy (needs Instruments on the phone) and the local server on the phone
(iOS asks the user for local network access).

## Reproduce

The benchmark lives in [DogecoinExplorer-iOS](https://github.com/sjapi/DogecoinExplorer-iOS)
(branch `gabriel`, commit `36d4817`): `DogecoinExplorerUnitTests/BenchmarkTests.swift` and
`Benchmarks/server.py`.

```sh
# remote, on a phone
TEST_RUNNER_BENCH_REMOTE=1 xcodebuild test -project DogecoinExplorer.xcodeproj \
  -scheme DogecoinExplorer -configuration Release ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=YES \
  -destination 'id=<device id>' -only-testing:DogecoinExplorerUnitTests/BenchmarkTests/testRemote

# local, in the simulator
python3 Benchmarks/server.py 8099 &
TEST_RUNNER_BENCH_LOCAL=http://127.0.0.1:8099 xcodebuild test -project DogecoinExplorer.xcodeproj \
  -scheme DogecoinExplorer -configuration Release ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=YES \
  -destination 'platform=iOS Simulator,name=iPhone 17' -only-testing:DogecoinExplorerUnitTests/BenchmarkTests/testLocal
```
