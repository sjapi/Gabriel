# Updating curl, OpenSSL, nghttp2, ngtcp2 and nghttp3

Gabriel builds five libraries from source. Each one is a submodule in
`Vendor/`, pinned to a release tag. `deps.lock` lists the tag and commit of each
one. This page says how a pin moves to a new release and how a release of
Gabriel follows.

## 1. Find out that an update exists

Three things tell you:

- **The CVE check** (`.github/workflows/cve.yml`, every day). It opens one issue
  per CVE in a pinned version, titled `CVE-XXXX-YYYY in curl 8.23.0`. The issue
  says which version fixes it.
  If the CVE does not affect Gabriel, add it to `cve-reviewed.txt` with the
  reason and close the issue: the check passes again, until the version changes.
- **The update workflow** (`.github/workflows/update-deps.yml`, every day,
  30 minutes after the CVE check). For each library with a newer stable
  release, it opens a pull request named `Update curl to 8.24.0` on the branch
  `deps/curl-8.24.0`. See [The update workflow](#the-update-workflow).
- **By hand**: `scripts/update-deps.sh --check` prints each library that has a
  newer release, with the pinned tag and the new tag.

## 2. Update one library

```sh
scripts/update-deps.sh curl                       # only curl, to its latest release
CURL_TAG=curl-8_24_0 scripts/update-deps.sh curl  # only curl, to this tag
scripts/update-deps.sh                            # every library to its latest release
```

The script moves the submodule, writes `deps.lock` and the version column of
`THIRD_PARTY_NOTICES.md`. The other libraries keep their pins. Update one
library per pull request, so that a problem points at one library.

## 3. Rebuild

```sh
scripts/build-deps.sh
```

The script keeps what it built before in `.build-deps/` and builds a library
again only when its pin changes, when the pin of a library it is built on
changes, or when `build-deps.sh` itself changes. curl is built on all four
others and ngtcp2 on OpenSSL. So:

| Change | Built again |
|---|---|
| curl | curl |
| nghttp2 or nghttp3 | that library and curl |
| OpenSSL | OpenSSL, ngtcp2 and curl |
| ngtcp2 | ngtcp2 and curl |
| `build-deps.sh` | everything |

CI does the same: it keeps `.build-deps/` in the GitHub Actions cache.

## 4. Test

```sh
swift test --filter CGabrielTests     # a few of these tests need the internet
swift test --filter GabrielNetTests
xcodebuild test -scheme Gabriel-Package -destination 'platform=iOS Simulator,name=iPhone 17'
python3 scripts/check-cves.py     # the new pins have no known CVE
```

Each module runs in its own process, as in CI. CI runs the same tests on every
pull request, with `GABRIEL_OFFLINE=1` (it skips the tests that need the internet).

## 5. Read the release notes

Before you merge, read what changed between the old and the new tag. For curl
that is `RELEASE-NOTES` in `Vendor/curl` (and https://curl.se/changes.html), for
the others their GitHub release page. Look for:

- **Build options.** `build-deps.sh` turns parts of OpenSSL and curl off
  (`no-...` for OpenSSL, `-DCURL_DISABLE_...=ON` and others for curl). An option
  that was renamed or removed is ignored without an error. To see the changes:

  ```sh
  git -C Vendor/curl fetch --depth 1 origin tag curl-8_23_0   # the old tag
  git -C Vendor/curl diff curl-8_23_0 HEAD -- CMakeLists.txt lib/curl_config-cmake.h.in
  ```

  For OpenSSL, look at `Configure` and `CHANGES.md`. The checks at the end of
  `build_curl` in `build-deps.sh` stop the build when HTTP/2, HTTP/3, Apple
  SecTrust or WebSockets are missing.
- **New compiler warnings** in the output of `build-deps.sh`. Warnings in the
  libraries do not stop the build. Read them; most come from the parts that are
  turned off.
- **Changes in behaviour** that a Gabriel user can see: TLS, certificate
  checks, HTTP/2 or HTTP/3, redirects, timeouts, WebSockets.
- **The license**: if `COPYING` or `LICENSE.txt` changed (for example the
  year), copy the new text into `THIRD_PARTY_NOTICES.md`.

- **Open upstream issues.** Check whether the new version fixes one of these.
  If it does, the test named in the issue reports that its known issue did not
  happen: follow the steps in the issue.

  | Library | Upstream issue | Gabriel issue |
  |---|---|---|
  | curl | [curl#24405](https://github.com/curl/curl/issues/24405): one TLS ticket per QUIC connection | [#36](https://github.com/sjapi/Gabriel/issues/36) |

Then add a line to the `[Unreleased]` section of `CHANGELOG.md`, for example
"curl 8.24.0, which fixes CVE-... (Medium), ...".

## 6. Commit and merge

```sh
git add Vendor/curl deps.lock THIRD_PARTY_NOTICES.md CHANGELOG.md
git commit -m "Update curl to 8.24.0"
```

In the pull request, write one `Closes #N` line for each CVE issue that the new
version fixes. GitHub closes those issues when the pull request is merged. The
next CVE check runs on `main` and finds nothing; it does not open the closed
issues again. If Gabriel is not affected by a CVE (for example the feature is
not built), close its issue with a comment that says why.

## 7. Release

A fixed CVE reaches apps only with a new release, because apps use the
xcframework zips of a release, not `Vendor/`. For a security fix, release soon:

1. Add the version section to `CHANGELOG.md` (move the `[Unreleased]` lines).
2. `scripts/release.sh X.Y.Z --upload`: builds everything from scratch, zips
   the xcframeworks, writes the checksums into `Package.swift` and uploads the
   zips to a draft release.
3. Open a pull request with `Package.swift` and `CHANGELOG.md`, merge it, tag
   the merge commit and publish the draft release. The script prints these
   steps.

A fix only in a library is a patch release (0.2.0 to 0.2.1), unless the
update changes what Gabriel can do.

## The update workflow

`.github/workflows/update-deps.yml` runs every day and on manual dispatch
(Actions, "Dependency update", "Run workflow"; you can give one library and a
tag). For each library with a newer release it:

1. runs `scripts/update-deps.sh <library>` on a new branch
   `deps/<library>-<version>` from `main`,
2. runs the CVE check on the new pins and finds the open CVE issues that the
   new version fixes,
3. opens a pull request with `Closes #N` lines for those issues and the CVE
   check output,
4. starts CI on the branch, which builds the libraries and runs every test.

It skips a library that already has an open pull request (on a `deps/`
branch, or with a title like `Update curl to 8.24.0`), and a version whose
pull request was closed before. It never merges and never releases. It
uses `GITHUB_TOKEN` with only the permissions it needs.

The workflows of a pull request opened with `GITHUB_TOKEN` do not start on
their own: GitHub shows "Approve and run workflows" on the pull request, and
CI and the CVE check run after a maintainer clicks it (closing and reopening
the pull request also starts them). So that the result is there before that,
the workflow also starts CI on the branch itself (`ci.yml` has
`workflow_dispatch` for this); find that run in the Actions tab under CI, on
the `deps/` branch.

What is left for you: read the release notes (step 5), add the CHANGELOG
line, push it to the branch, merge, and release (step 7).

Opening the pull request needs the repository setting "Allow GitHub Actions
to create and approve pull requests" (Settings, Actions, General). While it is
off, the workflow still pushes the branch and starts CI on it, and then opens
an issue `Update <library> to <version>` (or updates the open one for that
library) with a link to open the pull request by hand and a link to the CI run.
