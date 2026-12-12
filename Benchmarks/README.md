# Benchmarks

Gabriel against URLSession in the same app, the same process and the same conditions.
Each run is one file in `results/`, named `YYYY-MM-DD-<device>.md` (with a short suffix
for a second run on the same day), and is never edited afterwards: compare files to see
how Gabriel changes over time.

## Latest: [2026-12-12, iPhone Air, local and real servers](results/2026-12-12-iphone-air.md)

| Scenario | Gabriel | URLSession |
|---|---|---|
| Phone, CPU per small request (h1 / h2 / h3, local server) | **0.34 / 0.48 / 0.61 ms** | 1.53 / 1.57 / 1.74 ms |
| Phone, new h2 client, local server | **35 ms** | 42 ms |
| Phone, 100 small at once over h2, local server | **32 ms** | 50 ms |
| Phone, 64 MB over h1: CPU, memory | **0.21 s, +64 MB** | 0.53 s, +106 MB |
| Phone, new client to Cloudflare (`.http3` vs URLSession) | **97 ms** | 102 ms |
| Phone, 10 MB download from Cloudflare | 669 ms | **578 ms** |

Median wall time, Wi-Fi. On an open connection Gabriel uses 2 to 4.5 times less CPU per small
request on every protocol. URLSession was faster on the 10 MB download, over 5 runs only.
Details and method are in the result file.

## History

- [2026-12-12, iPhone Air](results/2026-12-12-iphone-air.md): Gabriel `0e25001`, GabrielPerf
  harness, local server over h1, h2 and h3 and real servers; CPU per small request on an open connection 2 to 4.5 times lower
- [2026-12-07, simulator, HTTP/3](results/2026-12-07-simulator-http3.md): `http3` branch,
  `.http3` vs `.automatic` vs URLSession; cold request to dogechain.com 227 ms to 161 ms
- [2026-12-05, iPhone Air, HTTP/2](results/2026-12-05-iphone-air-http2.md): Gabriel `99b7d8c`,
  HTTP/2 with nghttp2; parallel requests 355 ms to 197 ms, app +0.2 MB
- [2026-12-05, iPhone Air](results/2026-12-05-iphone-air.md): first run, Gabriel `5ccbd1d`, HTTP/1.1 only
