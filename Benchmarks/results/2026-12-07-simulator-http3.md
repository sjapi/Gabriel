# 2026-12-07: Gabriel with HTTP/3, simulator

Gabriel on the `http3` branch (curl 8.23.0, OpenSSL 4.1.1, nghttp2 1.71.0, ngtcp2 1.26.0,
nghttp3 1.19.0) in four clients in the same test process, Release build:

- **Gabriel**: `.automatic` (HTTP/2 over TCP)
- **Gabriel h3**: `.http3` (QUIC, raced against TCP)
- **URLSession**: ephemeral configuration, no cache, 6 connections per host
- **URLSession h3**: the same, with `assumesHTTP3Capable` on every request

Environment: iPhone 17 simulator (iOS 26.3.1) on a MacBook Air M4, macOS 26.0.1, Xcode 26.3,
Wi-Fi. Harness: DogecoinExplorer `BenchmarkTests.testRemoteGabrielHTTP3`. The raw log is
[2026-12-07-simulator-http3/run1.txt](2026-12-07-simulator-http3/run1.txt).

p50 / p90 wall time over all runs; CPU is the p50 user + system time of the whole process
during a run. The client that goes first changes on every run. Every request used the
protocol named in the client's name, with no errors. Thermal state stayed nominal (0).

## dogechain.com (Cloudflare), 96 bytes of JSON

| Scenario | Gabriel | Gabriel h3 | URLSession | URLSession h3 |
|---|---|---|---|---|
| Cold: new client per request, 12 runs | 227 / 259 ms, 8.8 ms CPU | **161 / 183 ms**, 9.6 ms CPU | 247 / 313 ms, 20.2 ms CPU | 164 / 186 ms, 23.2 ms CPU |
| Warm: 10 in a row, 6 runs | 744 / 885 ms, 15.8 ms CPU | 714 / 1084 ms, 19.8 ms CPU | 767 / 808 ms, 36.8 ms CPU | **700 / 925 ms**, 44.1 ms CPU |
| Parallel: 20 at once, 3 runs | 141 / 176 ms, 6.8 ms CPU | **79 / 85 ms**, 6.4 ms CPU | 149 / 216 ms, 18.2 ms CPU | 82 / 122 ms, 25.3 ms CPU |

## www.cloudflare.com/cdn-cgi/trace, about 220 bytes

| Scenario | Gabriel | Gabriel h3 | URLSession | URLSession h3 |
|---|---|---|---|---|
| Cold, 12 runs | **123 / 186 ms**, 8.4 ms CPU | 131 / 169 ms, 8.9 ms CPU | 132 / 197 ms, 17.7 ms CPU | 172 / 178 ms, 23.6 ms CPU |
| Warm: 10 in a row, 6 runs | 433 / 468 ms, 11.7 ms CPU | 443 / 461 ms, 14.3 ms CPU | 472 / 492 ms, 33.6 ms CPU | **426 / 463 ms**, 41.3 ms CPU |
| Parallel: 20 at once, 3 runs | 46 / 52 ms, 6.5 ms CPU | **39 / 44 ms**, 5.7 ms CPU | 54 / 59 ms, 18.9 ms CPU | 50 / 54 ms, 25.3 ms CPU |

## cdn.jsdelivr.net, 1.2 MB file on a warm client, 6 runs

| Gabriel | Gabriel h3 | URLSession | URLSession h3 |
|---|---|---|---|
| **52 / 474 ms**, 6.9 ms CPU | 142 / 194 ms, 9.5 ms CPU | 136 / 672 ms, 16.5 ms CPU | 57 / 416 ms, 17.6 ms CPU |

## Summary

- On a new connection to a far server (dogechain.com), `.http3` saves about 65 ms (one round
  trip), 29% of the cold request, and matches URLSession with `assumesHTTP3Capable`.
  Against a near Cloudflare edge the gain is gone: one round trip is a few milliseconds.
- On a warm connection the protocol hardly matters; `.http3` uses about 25% more CPU than
  HTTP/2 in Gabriel, and still less than half of URLSession's.
- 20 parallel requests finish faster over HTTP/3 on both hosts, here mostly because the
  connection setup is shorter.
- For the 1.2 MB download Gabriel over HTTP/2 was clearly fastest at p50; over QUIC curl's
  userspace stack was slower than URLSession's (142 vs 57 ms p50). Only 6 runs and a
  noisy p90 for the TCP clients: treat this row as a hint, not a result.
- These are simulator numbers on one network; a phone run is still to do.
