# 2026-12-12: Gabriel vs URLSession on a phone, local server and real servers

Gabriel `0e25001` (curl 8.24.0, OpenSSL 4.1.1 without DH and CMAC, nghttp2 1.71.0,
ngtcp2 1.26.0, nghttp3 1.19.0) against URLSession, in the same test process, Release build.
First phone run with the GabrielPerf harness (`Benchmarks/GabrielPerf`, run through
`Host/PerfHost.xcodeproj`).

Environment:

- Phone: iPhone Air, iOS 26.5.1, Wi-Fi, connected by cable
- Local server: Caddy 2.11.9 on a MacBook Air M4 (macOS 26.0.1) on the same Wi-Fi, with a
  throwaway CA that both clients trust and nothing else
- URLSession: ephemeral configuration, no cache, 6 connections per host (Gabriel's default)
- Clients: `Gabriel` is `.automatic`, `Gabriel h3` is `.http3`, `URLSession h3` sets
  `assumesHTTP3Capable` on every request

Wall time is p50 / p95 over all runs. CPU per request is the p50 user + system time of the
whole process during a run, divided by the requests in it. Memory is the peak
`phys_footprint` above the level before the run. The client that goes first changes on every
run. No request failed, and thermal state stayed nominal (0). The raw lines are in
[2026-12-12-iphone-air/](2026-12-12-iphone-air/).

## Local server over Wi-Fi

Both clients use the same protocol, so this compares the cost of the clients. Wi-Fi sets the
latency (about 9 ms) and the speed (7 to 9 MB/s), so wall times of requests on an open
connection and of downloads are about the same for both.

| Scenario | Gabriel | URLSession | CPU per request, G / U |
|---|---|---|---|
| h1, new client per request, 30 runs | 17.6 / 19.2 ms | 18.6 / 21.6 ms | **1.7** / 3.9 ms |
| h2, new client per request, 30 runs | **34.8 / 39.3 ms** | 41.7 / 47.6 ms | **5.7** / 10.2 ms |
| h3, new client per request, 30 runs | **27.8 / 31.1 ms** | 34.7 / 38.1 ms | **6.1** / 9.9 ms |
| h1, 200 small in a row, each request | 8.9 / 10.0 ms | 8.9 / 10.2 ms | **0.34** / 1.53 ms |
| h2, 200 small in a row, each request | 9.1 / 11.1 ms | 9.1 / 11.3 ms | **0.48** / 1.57 ms |
| h3, 200 small in a row, each request | 8.2 / 10.9 ms | 9.3 / 11.1 ms | **0.61** / 1.74 ms |
| h1, 100 small at once, 10 runs | 195 / 209 ms | 215 / 225 ms | **0.28** / 1.05 ms |
| h2, 100 small at once, 10 runs | **31.6 / 40.0 ms** | 50.5 / 55.4 ms | **0.21** / 0.48 ms |
| h3, 100 small at once, 10 runs | 44.7 / 64.7 ms | 44.6 / 50.1 ms | **0.23** / 0.56 ms |
| h1, 64 MB, 6 runs | 8.4 s, +64 MB | 8.5 s, +106 MB | **214** / 535 ms |
| h2, 64 MB, 6 runs | 8.2 s, +60 MB | 8.5 s, +61 MB | **453** / 711 ms |
| h3, 64 MB, 6 runs | 9.1 s, +60 MB | 9.9 s, +56 MB | **813** / 1137 ms |

10 x 4 MB in a row: the same wall time for both (5.0 to 5.5 s), Gabriel used less CPU on h1
and h2 (14 / 31 ms and 29 / 37 ms per request) and the same on h3 (51 ms).

## Real servers over Wi-Fi

`www.cloudflare.com/cdn-cgi/trace`, `dogechain.com/api/v1/address/balance/...` (both behind
Cloudflare) and a 10 MB download from `speed.cloudflare.com` (HTTP/1.1 for every client).
URLSession picked HTTP/3 on its own; `Gabriel` (`.automatic`) used HTTP/2.

| Scenario | Gabriel | Gabriel h3 | URLSession | URLSession h3 |
|---|---|---|---|---|
| Cloudflare, new client per request, 12 runs | 129 / 136 ms | **97 / 105 ms** | 102 / 113 ms | 97 / 106 ms |
| Cloudflare, 10 in a row, each request | 38.9 / 41.9 ms | 36.1 / 39.9 ms | 38.8 / 42.5 ms | 35.0 / 41.1 ms |
| Cloudflare, 20 at once, 4 runs | 52 / 65 ms | **46 / 53 ms** | 54 / 56 ms | 55 / 58 ms |
| dogechain, new client per request, 12 runs | 196 / 461 ms | 155 / 166 ms | 152 / 171 ms | 160 / 184 ms |
| dogechain, 10 in a row, each request | 66.5 / 88.1 ms | **61.5 / 70.9 ms** | 68.9 / 98.5 ms | 64.2 / 150.4 ms |
| dogechain, 20 at once, 4 runs | 112 / 535 ms | 103 / 105 ms | 110 / 162 ms | **86 / 107 ms** |
| 10 MB download, 5 runs | 669 / 769 ms | 635 / 1132 ms | **578 / 645 ms** | 621 / 715 ms |

CPU per request:

| Scenario | Gabriel | Gabriel h3 | URLSession | URLSession h3 |
|---|---|---|---|---|
| Cloudflare, 10 in a row | **0.88 ms** | 0.94 ms | 2.73 ms | 2.47 ms |
| dogechain, 10 in a row | **1.18 ms** | 1.38 ms | 2.77 ms | 2.88 ms |
| Cloudflare, 20 at once | 0.41 ms | **0.39 ms** | 1.32 ms | 1.38 ms |
| 10 MB download | **64 ms**, +9.5 MB | 65 ms, +9.6 MB | 91 ms, +22.1 MB | 91 ms, +9.6 MB |

## What it shows

- On a phone Gabriel uses 2 to 4.5 times less CPU per small request on an open connection
  than URLSession, on every protocol, and 1.6 to 2.3 times less for a new client per request.
  Wall time is the same or better, except the p95 of 100 at once over h3 (65 vs 50 ms).
- On new connections with the same protocol Gabriel is 15 to 20% faster (local h2 and h3).
- Against real servers, URLSession picks HTTP/3 by itself, so `.automatic` Gabriel is
  slower on new connections (129 vs 102 ms on Cloudflare). With `.http3` Gabriel is as fast as URLSession h3 (97 ms).
- The 10 MB download (HTTP/1.1 for all) was 2 to 14% faster with URLSession (578 vs 669 ms
  for the default clients), over 5 runs only. Gabriel used 30% less CPU there, and less memory
  than URLSession's default client.
