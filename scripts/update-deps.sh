#!/bin/sh
# Pins Vendor/curl, Vendor/openssl, Vendor/nghttp2, Vendor/ngtcp2 and
# Vendor/nghttp3 to their latest stable release tags on GitHub and records them
# in deps.lock and THIRD_PARTY_NOTICES.md.
#
#   scripts/update-deps.sh              every library to its latest release
#   scripts/update-deps.sh curl         only curl; the others keep their pins
#   scripts/update-deps.sh --check      print the libraries that have a newer release
#
# Override a version with CURL_TAG, OPENSSL_TAG, NGHTTP2_TAG, NGTCP2_TAG or NGHTTP3_TAG.
# Afterwards: scripts/build-deps.sh, run the tests, commit Vendor, deps.lock and
# THIRD_PARTY_NOTICES.md. See docs/UPDATING.md.
set -eu
cd "$(dirname "$0")/.."
LIBS="curl openssl nghttp2 ngtcp2 nghttp3"

latest() { # library -> its newest stable release tag
    case $1 in
    curl) set -- https://github.com/curl/curl.git 'curl-*' '^curl-[0-9]+_[0-9]+_[0-9]+$' ;;
    openssl) set -- https://github.com/openssl/openssl.git 'openssl-*' '^openssl-[0-9]+\.[0-9]+\.[0-9]+$' ;;
    nghttp2) set -- https://github.com/nghttp2/nghttp2.git 'v*' '^v[0-9]+\.[0-9]+\.[0-9]+$' ;;
    ngtcp2) set -- https://github.com/ngtcp2/ngtcp2.git 'v*' '^v[0-9]+\.[0-9]+\.[0-9]+$' ;;
    nghttp3) set -- https://github.com/ngtcp2/nghttp3.git 'v*' '^v[0-9]+\.[0-9]+\.[0-9]+$' ;;
    esac
    tag=$(git ls-remote --tags --refs "$1" "$2" | sed 's#.*refs/tags/##' | grep -E "$3" | sort -V | tail -1)
    [ -n "$tag" ] || { echo "no release tag found in $1" >&2; exit 1; }
    echo "$tag"
}
pinned() { awk -v n="$1" '$1 == n { print $2 }' deps.lock; }
override() { eval "echo \"\${$(echo "$1" | tr a-z A-Z)_TAG:-}\""; }

if [ "${1:-}" = "--check" ]; then
    for lib in $LIBS; do
        new=$(latest "$lib")
        [ "$new" = "$(pinned "$lib")" ] || echo "$lib $(pinned "$lib") $new"
    done
    exit 0
fi

pin() { # library, tag
    dir=Vendor/$1
    # an empty submodule dir would make the git commands below act on Gabriel itself
    [ -e "$dir/.git" ] || git submodule update --init --checkout --depth 1 "$dir"
    git -C "$dir" fetch --quiet --depth 1 origin "refs/tags/$2:refs/tags/$2"
    git -C "$dir" -c advice.detachedHead=false checkout --quiet "$2"
    commit=$(git -C "$dir" rev-parse HEAD)
    printf '%s %s %s\n' "$1" "$2" "$commit" >> deps.lock.new
    # the version column of THIRD_PARTY_NOTICES.md
    sed -i.bak -E "s/^\| $1 \| \`[^\`]*\` \(\`[0-9a-f]*\`\)/| $1 | \`$2\` (\`$(echo "$commit" | cut -c1-7)\`)/" THIRD_PARTY_NOTICES.md
    rm -f THIRD_PARTY_NOTICES.md.bak
}

ONLY=${*:-$LIBS}
for lib in $ONLY; do # unknown names stop before anything changes
    case " $LIBS " in *" $lib "*) ;; *) echo "unknown library: $lib (one of: $LIBS)" >&2; exit 1 ;; esac
done
trap 'rm -f deps.lock.new' EXIT
echo "# name tag commit — written by scripts/update-deps.sh" > deps.lock.new
for lib in $LIBS; do
    tag=$(override "$lib")
    case " $ONLY " in
    *" $lib "*) tag=${tag:-$(latest "$lib")} ;;
    *) tag=${tag:-$(pinned "$lib")} ;;
    esac
    if [ "$tag" = "$(pinned "$lib")" ]; then
        awk -v n="$lib" '$1 == n' deps.lock >> deps.lock.new # unchanged: no fetch
    else
        pin "$lib" "$tag"
    fi
done
mv deps.lock.new deps.lock
# nghttp3 builds its own submodule (lib/sfparse) at the commit its tag records
if [ -e Vendor/nghttp3/.git ]; then
    git -C Vendor/nghttp3 submodule update --init --depth 1 lib/sfparse
    sfparse=$(git -C Vendor/nghttp3 rev-parse HEAD:lib/sfparse | cut -c1-7)
    sed -i.bak -E "s/^\| sfparse \(inside nghttp3\) \| \`[0-9a-f]*\`/| sfparse (inside nghttp3) | \`$sfparse\`/" THIRD_PARTY_NOTICES.md
    rm -f THIRD_PARTY_NOTICES.md.bak
fi

cat deps.lock
