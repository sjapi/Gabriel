# 2026-12-05: Gabriel vs URLSession, with HTTP/2

Gabriel `99b7d8c` (curl 8.23.0, OpenSSL 4.1.1, nghttp2 1.71.0, HTTP/2 over TLS) against
URLSession, inside the same test process, Release build. Second run of the day, after
HTTP/2 was added; the first run is [2026-12-05-iphone-air.md](2026-12-05-iphone-air.md).

Environment:

- Phone: iPhone Air, iOS 26.5.1, Wi-Fi
- Simulator: iPhone 17 (iOS 26.2 SDK) on a MacBook Air M4, macOS 26.0.1, Xcode 26.3
- URLSession: ephemeral configuration, no cache, 6 connections per host (Gabriel's default)

p50 / p90 over all runs. CPU is user + system time of the whole process during a run.
Memory is the peak `phys_footprint` above the level before the scenario.

## Remote API, iPhone Air

`GET https://dogechain.com/api/v1/address/balance/<address>` (96 bytes of JSON) through Cloudflare.
URLSession negotiated **HTTP/3 (QUIC)**; Gabriel used **HTTP/2** (it used HTTP/1.1 in the first run).

| Scenario | Wall, Gabriel | Wall, URLSession | CPU, Gabriel | CPU, URLSession | Threads peak G / U | Memory peak G / U |
|---|---|---|---|---|---|---|
| Cold: new client per request (DNS, connect, TLS), 15 runs | 196 / 210 ms | **156 / 168 ms** | **11.5 ms** | 19.3 ms | 18 / 15 | +1.7 / +1.5 MB |
| Warm: 10 requests in a row on one client, 8 runs | **735 / 847 ms** | 752 / 805 ms | **23.0 ms** | 47.5 ms | 15 / 12 | +0.6 / +0.7 MB |
| Parallel: 20 requests at once, 8 runs | 197 / 235 ms | **164 / 274 ms** | **17.3 ms** | 34.9 ms | 16 / 13 | +0.5 / +0.4 MB |

Thermal state stayed nominal (0) for the whole run. The client that goes first alternates
on every run.

Compared with the first run (HTTP/1.1):

| Scenario | Gabriel, HTTP/1.1 | Gabriel, HTTP/2 | URLSession, first run | URLSession, this run |
|---|---|---|---|---|
| Cold, wall p50 | 175 ms | 196 ms | 133 ms | 156 ms |
| Warm x10, wall p50 | 705 ms | 735 ms | 766 ms | 752 ms |
| Parallel x20, wall p50 | 355 ms | **197 ms** | 157 ms | 164 ms |
| Parallel x20, CPU p50 | 42.6 ms | **17.3 ms** | 38.8 ms | 34.9 ms |
| Parallel x20, threads peak | 28 | 16 | 15 | 13 |

## Local server, simulator

Plain HTTP/1.1 server on the Mac (`127.0.0.1`), so both clients use the same protocol
and the network adds almost nothing: this measures the cost of the client itself.
Plain `http://` stays on HTTP/1.1, so HTTP/2 does not show here.

| Scenario | Wall, Gabriel | Wall, URLSession | CPU, Gabriel | CPU, URLSession | Threads peak G / U | Memory peak G / U |
|---|---|---|---|---|---|---|
| 200 small requests in a row, 6 runs | **42 / 56 ms** | 219 / 243 ms | **19.1 ms** | 191.6 ms | 13 / 11 | +0.9 / +0.9 MB |
| 100 small requests at once, 6 runs | **12 / 14 ms** | 80 / 82 ms | **12.3 ms** | 84.4 ms | 21 / 19 | +3.0 / +2.8 MB |
| 10 x 4 MB in a row, 6 runs | **26 / 30 ms** | 40 / 49 ms | **20.3 ms** | 37.1 ms | 21 / 19 | **+4.0** / +8.1 MB |

## App size

DogecoinExplorer, Release build for iOS devices (`generic/platform=iOS`, no code signing),
with Gabriel before and after nghttp2:

| | URLSession | Gabriel, HTTP/1.1 | Gabriel, HTTP/2 |
|---|---|---|---|
| .app | 1.1 MB | 6.7 MB | 6.9 MB |
| executable | 0.7 MB | 6.3 MB | 6.5 MB (+0.2 MB: nghttp2) |

## What it means

- HTTP/2 fixes the biggest gap of the first run. 20 parallel requests now share one
  connection instead of opening 6 TCP + TLS connections: wall time went from 355 ms to
  197 ms, CPU from 42.6 ms to 17.3 ms and peak threads from 28 to 16. URLSession with
  HTTP/3 is still about 30 ms faster at p50, but Gabriel has the better p90 (235 vs 274 ms)
  and uses half the CPU.
- Cold requests are about 20 ms slower for both clients than in the first run, so the
  network was slower this time. HTTP/2 does not make the first connection faster: it still
  needs TCP + TLS, while HTTP/3 needs fewer round trips. The gap to URLSession stayed about
  the same (40 ms).
- Warm requests are still bound by the server round trip (about 70 ms) for both; Gabriel
  uses half the CPU.
- The local numbers did not change in a meaningful way: the HTTP/1.1 code path is the same.
- nghttp2 adds about 0.2 MB to the app.

Not measured: energy (needs Instruments on the phone), the local server on the phone
(iOS asks the user for local network access), and Gabriel with `.http1` against the same
remote server in the same run (the first run is the HTTP/1.1 baseline).

## Reproduce

The benchmark lives in [DogecoinExplorer-iOS](https://github.com/sjapi/DogecoinExplorer-iOS)
(branch `gabriel`, commit `36d4817`): `DogecoinExplorerUnitTests/BenchmarkTests.swift` and
`Benchmarks/server.py`. It uses Gabriel from `../Gabriel`, here on commit `99b7d8c`.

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

# app size
xcodebuild build -project DogecoinExplorer.xcodeproj -scheme DogecoinExplorer -configuration Release \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
```
