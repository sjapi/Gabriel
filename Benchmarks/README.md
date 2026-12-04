# Benchmarks

Gabriel against URLSession in the same app, the same process and the same conditions.
Each run is one file in `results/`, named `YYYY-MM-DD-<device>.md`, and is never edited
afterwards: compare files to see how Gabriel changes over time.

## Latest: [2026-12-05, iPhone Air](results/2026-12-05-iphone-air.md)

| Scenario | Gabriel | URLSession |
|---|---|---|
| Phone, cold request (HTTP/1.1 vs HTTP/3) | 175 ms | **133 ms** |
| Phone, 10 warm requests in a row | **705 ms** | 766 ms |
| Phone, 20 parallel requests (HTTP/1.1 vs HTTP/3) | 355 ms | **157 ms** |
| Simulator, 200 local requests, same protocol | **54 ms**, 22 ms CPU | 260 ms, 219 ms CPU |
| Simulator, 10 x 4 MB local, same protocol | **31 ms**, +4 MB | 49 ms, +8 MB |
| App size | +5.6 MB | system |

Median wall time. Over the internet URLSession wins where HTTP/3 helps; with the same
protocol Gabriel is faster and uses less CPU. Details and method are in the result file.

## History

- [2026-12-05, iPhone Air](results/2026-12-05-iphone-air.md): first run, Gabriel `5ccbd1d`
