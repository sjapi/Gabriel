# Benchmarks

Gabriel against URLSession in the same app, the same process and the same conditions.
Each run is one file in `results/`, named `YYYY-MM-DD-<device>.md` (with a short suffix
for a second run on the same day), and is never edited afterwards: compare files to see
how Gabriel changes over time.

## Latest: [2026-12-05, iPhone Air, HTTP/2](results/2026-12-05-iphone-air-http2.md)

| Scenario | Gabriel | URLSession |
|---|---|---|
| Phone, cold request (HTTP/2 vs HTTP/3) | 196 ms | **156 ms** |
| Phone, 10 warm requests in a row | **735 ms** | 752 ms |
| Phone, 20 parallel requests (HTTP/2 vs HTTP/3) | 197 ms, 17 ms CPU | **164 ms**, 35 ms CPU |
| Simulator, 200 local requests, same protocol | **42 ms**, 19 ms CPU | 219 ms, 192 ms CPU |
| Simulator, 10 x 4 MB local, same protocol | **26 ms**, +4 MB | 40 ms, +8 MB |
| App size | +5.8 MB | system |

Median wall time. With HTTP/2, 20 parallel requests take 197 ms instead of 355 ms
(HTTP/1.1, first run) and use less than half the CPU. URLSession still wins on new
connections, where HTTP/3 helps; with the same protocol Gabriel is faster and uses less
CPU. Details and method are in the result file.

## History

- [2026-12-07, simulator, HTTP/3](results/2026-12-07-simulator-http3.md): `http3` branch,
  `.http3` vs `.automatic` vs URLSession; cold request to dogechain.com 227 ms to 161 ms
- [2026-12-05, iPhone Air, HTTP/2](results/2026-12-05-iphone-air-http2.md): Gabriel `99b7d8c`,
  HTTP/2 with nghttp2; parallel requests 355 ms to 197 ms, app +0.2 MB
- [2026-12-05, iPhone Air](results/2026-12-05-iphone-air.md): first run, Gabriel `5ccbd1d`, HTTP/1.1 only
