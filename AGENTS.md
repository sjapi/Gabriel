# AGENTS.md

Instructions for coding agents working on this repository. Using Gabriel in an
app instead? Read https://sjapi.github.io/Gabriel/llms-full.txt.

## What this is

An HTTP client for iOS and macOS: a C core on libcurl + OpenSSL + nghttp2
(built from source) and a thin Swift async/await layer on top.

| Path | What |
|---|---|
| `Sources/CGabriel/` | C99 core. Public header `include/gabriel.h`, prefix `gab_` / `GAB_` |
| `Sources/GabrielNet/` | Swift API. `Gabriel.swift`: client, Request, Response, Error, C bridge. `API.swift`: verbs, auth, retry, bodies. `WebSocket.swift`: WebSockets |
| `Sources/GabrielNet/Gabriel.docc/` | DocC articles |
| `Tests/GabrielTestSupport/test_server.c` | in-process HTTP/HTTPS server every test talks to; HTTP/2 over TLS with `ts_server_start_http2` |
| `Tests/CGabrielTests/`, `Tests/GabrielNetTests/` | Swift Testing suites |
| `Vendor/curl`, `Vendor/openssl`, `Vendor/nghttp2` | pinned submodules (`deps.lock`); never edit |
| `Artifacts/` | built xcframeworks, gitignored |

The Swift module is `GabrielNet` (`import GabrielNet`); its main type is
`Gabriel`. The module cannot be named after the type.

## Setup, build, test

1. `git submodule update --init --depth 1 Vendor/curl Vendor/openssl Vendor/nghttp2`
2. `brew install cmake` then `scripts/build-deps.sh` (about 5 minutes; needed
   once, and after `deps.lock` changes). Without `Artifacts/` nothing builds.
3. `swift test` runs every test on macOS. `GABRIEL_OFFLINE=1 swift test` skips
   the one test that needs the internet.
4. iOS: `xcodebuild test -scheme Gabriel-Package -destination 'platform=iOS Simulator,name=iPhone 17'`.
   A test that fails only with "failed to launch" is a simulator flake: rerun it alone.
5. `scripts/docs.sh` builds the docs and fails on any warning or undocumented
   public symbol. Run it after changing public API or articles.
6. CI (`.github/workflows/ci.yml`) runs steps 2 to 5 on every push to `main` and
   every pull request; `Artifacts/` is cached on `deps.lock` and `build-deps.sh`.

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

## Gotchas

- `swift build` in a fresh clone fails until step 2 has run: the binary targets
  point at `Artifacts/`.
- `.build` caches absolute paths. After moving the folder: `rm -rf .build`.
- `swift package dump-symbol-graph` exits non-zero on the test bundle; the
  library graphs are still written (`scripts/docs.sh` relies on that).
