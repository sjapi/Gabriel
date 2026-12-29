# AGENTS.md

Instructions for coding agents working on this repository. Using Gabriel in an
app instead? Read https://sjapi.github.io/Gabriel/llms-full.txt.

## What this is

An HTTP client for iOS and macOS: a C core on libcurl + OpenSSL + nghttp2
(HTTP/2) + ngtcp2 and nghttp3 (HTTP/3), built from source, and a thin Swift
async/await layer on top.

| Path | What |
|---|---|
| `Sources/CGabriel/` | C99 core. Public header `include/gabriel.h`, prefix `gab_` / `GAB_` |
| `Sources/GabrielNet/` | Swift API. `Gabriel.swift`: client, Request, Response, Error, C bridge. `API.swift`: verbs, auth, retry, bodies. `WebSocket.swift`: WebSockets. `Events.swift`: server-sent events |
| `Sources/GabrielNet/Gabriel.docc/` | DocC articles |
| `Tests/GabrielTestSupport/test_server.c` | in-process HTTP/HTTPS server every test talks to; HTTP/2 over TLS with `ts_server_start_http2`, HTTP/3 over QUIC (same port number, UDP) with `ts_server_start_http3` |
| `Tests/CGabrielTests/`, `Tests/GabrielNetTests/` | Swift Testing suites |
| `Vendor/curl`, `Vendor/openssl`, `Vendor/nghttp2`, `Vendor/ngtcp2`, `Vendor/nghttp3` | pinned submodules (`deps.lock`); never edit |
| `Artifacts/` | xcframeworks built by `scripts/build-deps.sh`, gitignored |
| `scripts/release.sh` | builds, zips and checksums the xcframeworks for a release, updates `Package.swift` |

The Swift module is `GabrielNet` (`import GabrielNet`); its main type is
`Gabriel`. The module cannot be named after the type.

## Setup, build, test

1. `git submodule update --init --checkout --depth 1 Vendor/curl Vendor/openssl Vendor/nghttp2 Vendor/ngtcp2 Vendor/nghttp3`
   (`scripts/build-deps.sh` also moves each one to its pin in `deps.lock`, and
   fetches nghttp3's own submodule `lib/sfparse`). `.gitmodules` sets `update = none` so
   SwiftPM does not clone the sources (2 GB with OpenSSL's own submodules) for
   package users; `--checkout` overrides it.
2. `brew install cmake` then `scripts/build-deps.sh` (about 5 to 10 minutes the
   first time). It writes `Artifacts/`. Run it again after `deps.lock` changes:
   it builds again only the libraries whose pin changed and those built on them.
   Without `Artifacts/` the package uses the release zips instead.
3. `swift test` runs every test on macOS. `GABRIEL_OFFLINE=1 swift test` skips
   the one test that needs the internet.
4. iOS: `xcodebuild test -scheme Gabriel-Package -destination 'platform=iOS Simulator,name=iPhone 17'`.
   A test that fails only with "failed to launch" is a simulator flake: rerun it alone.
5. `scripts/docs.sh` builds the docs and fails on any warning or undocumented
   public symbol. Run it after changing public API or articles.
6. CI (`.github/workflows/ci.yml`) runs steps 2 to 5 on every push to `main` and
   every pull request; `Artifacts/` is cached on `deps.lock` and `build-deps.sh`,
   and `.build-deps/` is cached so that a new pin builds only what changed.

## Rules

- C stays C99 with no new dependencies. Swift stays Swift 6 with strict concurrency.
- Every public symbol (Swift and C) needs a doc comment; C uses `/** */` and `/**< */`.
- Code samples in `Gabriel.docc` are mirrored in `Tests/GabrielNetTests/DocExampleTests.swift`.
  Change both together.
- New behaviour gets a test. Network behaviour is tested against the test
  server; add a route to `test_server.c` rather than calling the internet.
- Prefer the smallest API: one obvious way to do a thing. Do not add a public
  type when a parameter or a nested type will do.
- Commits: one independent change each, a one-line message in the imperative
  ("Add upload progress"), tests in the same commit.

## Dependencies: local or released

`Package.swift` takes curl, OpenSSL, nghttp2, ngtcp2 and nghttp3 from `Artifacts/` when that
folder exists, otherwise from the zips on the GitHub release `depsVersion`
(what app developers get; ngtcp2 and nghttp3 only from releases that have
their zips, from 0.2.0 on; 0.1.0 has none). `GABRIEL_LOCAL_DEPS=1` forces `Artifacts/`,
`GABRIEL_LOCAL_DEPS=0` forces the release zips. The package trait `NoHTTP3`
(in place of the default `HTTP3`) links `CCurlNoHTTP3`, a curl built without
ngtcp2 and nghttp3, instead of `CCurl`; `swift test --traits NoHTTP3` tests it
(the HTTP/3 tests are then skipped). CI builds `Artifacts/`, so it
tests the local build. Releasing: add a `CHANGELOG.md` section, then
`scripts/release.sh X.Y.Z` (semver, no "v"); it prints the remaining steps.

## CVE check

`.github/workflows/cve.yml` runs `scripts/check-cves.py` daily, on manual
dispatch and on pull requests that touch `deps.lock`. It queries OSV by each
pinned commit (after checking that a known-vulnerable canary commit still
returns advisories) plus curl's `vuln.json`, OpenSSL's CVE JSON records and
nghttp2's GitHub advisories, merged by CVE id. Exit 0 clean (or only CVEs
listed in `cve-reviewed.txt`, which do not affect Gabriel), 1 CVEs found,
2 a source failed (never reported as clean). Daily and manual runs open or
update one issue per CVE, titled `CVE-XXXX-YYYY in <library> <version>`; pull
requests only report. Its tests use recorded fixtures, no network:
`python3 -m unittest discover -s scripts/tests`. A finding is fixed by
`scripts/update-deps.sh <library>` to the reported version or later.
`.github/workflows/update-deps.yml` opens that pull request every day for each
library with a newer release. Procedure and checklist: `docs/UPDATING.md`.

## Gotchas

- SwiftPM caches the evaluated manifest by its content, not by whether
  `Artifacts/` exists. `scripts/build-deps.sh` clears that cache; after
  creating or deleting `Artifacts/` any other way, run `swift package purge-cache`
  (or set `GABRIEL_LOCAL_DEPS`).
- `Artifacts/` built before the `NoHTTP3` trait has no `CCurlNoHTTP3.xcframework`,
  and the package does not resolve: run `scripts/build-deps.sh` again.
- `.build` caches absolute paths. After moving the folder: `rm -rf .build`.
- `swift package dump-symbol-graph` exits non-zero on the test bundle; the
  library graphs are still written (`scripts/docs.sh` relies on that).
