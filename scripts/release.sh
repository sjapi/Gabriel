#!/bin/sh
# Prepares a release: builds the xcframeworks from scratch, adds each library's
# license, zips them for SwiftPM, and writes the version and checksums into Package.swift.
#
#   scripts/release.sh 0.2.0            build, zip, update Package.swift
#   scripts/release.sh 0.2.0 --upload   also upload the zips to a draft GitHub release
#
# Versions are semver without a "v" prefix. CHANGELOG.md needs a section for the
# version. The zips land in .build/release/; the checksums in Package.swift match
# only these zips, so upload exactly them (rerunning builds new ones).
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
VERSION=${1:-}
OUT=$ROOT/.build/release
NAMES="CCurl CCurlNoHTTP3 COpenSSL CNghttp2 CNgtcp2 CNghttp3"
license() { # xcframework name -> its library's license files in Vendor/
    case $1 in
    CCurl | CCurlNoHTTP3) echo Vendor/curl/COPYING ;;
    COpenSSL) echo Vendor/openssl/LICENSE.txt ;;
    CNghttp2) echo Vendor/nghttp2/COPYING ;;
    CNgtcp2) echo Vendor/ngtcp2/COPYING ;;
    CNghttp3) echo Vendor/nghttp3/COPYING Vendor/nghttp3/lib/sfparse/COPYING ;; # sfparse is compiled in
    esac
}

echo "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$' ||
    { echo "usage: scripts/release.sh X.Y.Z [--upload]  (semver, no v prefix)" >&2; exit 1; }
grep -q "^## \[$VERSION\]" CHANGELOG.md ||
    { echo "CHANGELOG.md has no '## [$VERSION]' section" >&2; exit 1; }

echo "==> building the xcframeworks from scratch"
rm -rf "$ROOT/.build-deps"
scripts/build-deps.sh

echo "==> zipping"
rm -rf "$OUT" && mkdir -p "$OUT"
for name in $NAMES; do
    # each zip carries its library's license; SwiftPM and Xcode ignore the extra file
    lics=$(license "$name")
    for lic in $lics; do [ -s "$lic" ] || { echo "missing license $lic for $name" >&2; exit 1; }; done
    # shellcheck disable=SC2086
    cat $lics > "Artifacts/$name.xcframework/LICENSE"
    ditto -c -k --sequesterRsrc --keepParent "Artifacts/$name.xcframework" "$OUT/$name.xcframework.zip"
    sum=$(swift package compute-checksum "$OUT/$name.xcframework.zip")
    # a library new in this release gets its line in depsChecksums
    grep -q "^    \"$name\": \"" Package.swift ||
        sed -i '' -E "/^let depsChecksums = \[/a\\
    \"$name\": \"$(printf '0%.0s' $(seq 64))\",
" Package.swift
    sed -i '' -E "s/(\"$name\": \")[0-9a-f]{64}\"/\1$sum\"/" Package.swift
    grep -q "\"$name\": \"$sum\"" Package.swift || { echo "Package.swift: no checksum line for $name" >&2; exit 1; }
    printf '%-10s %6s  %s\n' "$name" "$(du -h "$OUT/$name.xcframework.zip" | cut -f1)" "$sum"
done
sed -i '' -E "s/^let depsVersion = \".*\"/let depsVersion = \"$VERSION\"/" Package.swift
# what a consumer sees: the release URLs
GABRIEL_LOCAL_DEPS=0 swift package dump-package | grep -q "releases/download/$VERSION/CCurl.xcframework.zip" ||
    { echo "Package.swift does not point at $VERSION" >&2; exit 1; }

if [ "${2:-}" = "--upload" ]; then
    echo "==> uploading to the draft release $VERSION"
    if ! gh release view "$VERSION" >/dev/null 2>&1; then
        notes=$(awk -v v="$VERSION" '$0 ~ "^## \\[" v "\\]" {on=1; next} /^## \[/ {on=0} on' CHANGELOG.md)
        gh release create "$VERSION" --draft --title "$VERSION" --target "$(git rev-parse --abbrev-ref HEAD)" --notes "$notes"
    fi
    gh release upload "$VERSION" "$OUT"/*.zip --clobber
fi

cat <<EOF
==> done. Next:
  1. swift test && commit Package.swift ("Release $VERSION")
  2. upload $OUT/*.zip to the draft release $VERSION, unless --upload did
  3. after merging into main: git tag $VERSION <merge commit> && git push origin $VERSION
  4. gh release edit $VERSION --draft=false
EOF
