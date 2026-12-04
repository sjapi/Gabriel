#!/bin/sh
# Pins Vendor/curl, Vendor/openssl and Vendor/nghttp2 to their latest stable
# release tags on GitHub and records them in deps.lock. Override with CURL_TAG,
# OPENSSL_TAG or NGHTTP2_TAG.
# Afterwards: scripts/build-deps.sh, run the tests, commit Vendor and deps.lock.
set -eu
cd "$(dirname "$0")/.."

latest() { # repo, tag glob, stable-release regex
    git ls-remote --tags --refs "$1" "$2" | sed 's#.*refs/tags/##' | grep -E "$3" | sort -V | tail -1
}

pin() { # submodule dir, tag
    git -C "$1" fetch --quiet --depth 1 origin "refs/tags/$2:refs/tags/$2"
    git -C "$1" -c advice.detachedHead=false checkout --quiet "$2"
    printf '%s %s %s\n' "$(basename "$1")" "$2" "$(git -C "$1" rev-parse HEAD)"
}

CURL_TAG=${CURL_TAG:-$(latest https://github.com/curl/curl.git 'curl-*' '^curl-[0-9]+_[0-9]+_[0-9]+$')}
NGHTTP2_TAG=${NGHTTP2_TAG:-$(latest https://github.com/nghttp2/nghttp2.git 'v*' '^v[0-9]+\.[0-9]+\.[0-9]+$')}
OPENSSL_TAG=${OPENSSL_TAG:-$(latest https://github.com/openssl/openssl.git 'openssl-*' '^openssl-[0-9]+\.[0-9]+\.[0-9]+$')}

{
    echo "# name tag commit — written by scripts/update-deps.sh"
    pin Vendor/curl "$CURL_TAG"
    pin Vendor/openssl "$OPENSSL_TAG"
    pin Vendor/nghttp2 "$NGHTTP2_TAG"
} > deps.lock

cat deps.lock
