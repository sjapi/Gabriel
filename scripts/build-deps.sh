#!/bin/sh
# Builds static OpenSSL, nghttp2 (HTTP/2) and libcurl from the pinned sources in
# Vendor/ and packages them as Artifacts/COpenSSL.xcframework,
# Artifacts/CNghttp2.xcframework and Artifacts/CCurl.xcframework.
#
# Slices: iOS device (arm64), iOS simulator (arm64 + x86_64), macOS (arm64 +
# x86_64). Each architecture is built on its own, then lipo joins them.
# Requires: Xcode command line tools, perl, cmake (brew install cmake).
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$ROOT/.build-deps
OUT=$ROOT/Artifacts
IOS_MIN=17.0
MACOS_MIN=14.0
JOBS=$(sysctl -n hw.ncpu)

command -v cmake >/dev/null || { echo "cmake is required: brew install cmake" >&2; exit 1; }
[ -f "$ROOT/Vendor/curl/CMakeLists.txt" ] && [ -f "$ROOT/Vendor/nghttp2/CMakeLists.txt" ] ||
    git -C "$ROOT" submodule update --init --checkout --depth 1 Vendor/curl Vendor/openssl Vendor/nghttp2

# slice         arch    openssl-target             sdk              min-version flag                       cmake system
SLICES="
ios             arm64   ios64-xcrun                iphoneos         -mios-version-min=$IOS_MIN               iOS
sim-arm64       arm64   iossimulator-arm64-xcrun   iphonesimulator  -mios-simulator-version-min=$IOS_MIN     iOS
sim-x86_64      x86_64  iossimulator-x86_64-xcrun  iphonesimulator  -mios-simulator-version-min=$IOS_MIN     iOS
macos-arm64     arm64   darwin64-arm64             macosx           -mmacosx-version-min=$MACOS_MIN          Darwin
macos-x86_64    x86_64  darwin64-x86_64            macosx           -mmacosx-version-min=$MACOS_MIN          Darwin
"
# xcframework slice: the per-architecture builds it joins
FAT="
sim     sim-arm64 sim-x86_64
macos   macos-arm64 macos-x86_64
"

build_openssl() { # slice target sdk minflag (sdk is implied by the xcrun target)
    prefix=$WORK/$1/openssl
    [ -f "$prefix/lib/libcrypto.a" ] && return
    dir=$WORK/$1/openssl-build
    rm -rf "$dir" && mkdir -p "$dir"
    (
        cd "$dir"
        # extra compiler flags after the target come last, so our minimum OS wins
        perl "$ROOT/Vendor/openssl/Configure" "$2" "$4" --prefix="$prefix" --libdir=lib \
            no-shared no-tests no-apps no-docs no-module no-dso >/dev/null
        make -j"$JOBS" build_libs >/dev/null
        make install_dev >/dev/null
    )
}

build_nghttp2() { # slice sdk minversion system arch
    prefix=$WORK/$1/nghttp2
    [ -f "$prefix/lib/libnghttp2.a" ] && return
    dir=$WORK/$1/nghttp2-build
    rm -rf "$dir"
    cmake -S "$ROOT/Vendor/nghttp2" -B "$dir" -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SYSTEM_NAME="$4" -DCMAKE_OSX_SYSROOT="$2" -DCMAKE_OSX_ARCHITECTURES="$5" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$3" -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib \
        -DENABLE_LIB_ONLY=ON -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON -DBUILD_TESTING=OFF \
        -DENABLE_DOC=OFF -DENABLE_FAILMALLOC=OFF >/dev/null
    cmake --build "$dir" -j"$JOBS" >/dev/null
    cmake --install "$dir" >/dev/null
}

build_curl() { # slice sdk minversion system arch
    prefix=$WORK/$1/curl
    [ -f "$prefix/lib/libcurl.a" ] && return
    dir=$WORK/$1/curl-build
    rm -rf "$dir"
    cmake -S "$ROOT/Vendor/curl" -B "$dir" -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SYSTEM_NAME="$4" -DCMAKE_OSX_SYSROOT="$2" -DCMAKE_OSX_ARCHITECTURES="$5" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$3" -DCMAKE_INSTALL_PREFIX="$prefix" \
        -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON -DBUILD_CURL_EXE=OFF -DBUILD_TESTING=OFF \
        -DBUILD_LIBCURL_DOCS=OFF -DBUILD_MISC_DOCS=OFF -DENABLE_CURL_MANUAL=OFF \
        -DCURL_USE_OPENSSL=ON -DOPENSSL_USE_STATIC_LIBS=ON \
        -DOPENSSL_INCLUDE_DIR="$WORK/$1/openssl/include" \
        -DOPENSSL_SSL_LIBRARY="$WORK/$1/openssl/lib/libssl.a" \
        -DOPENSSL_CRYPTO_LIBRARY="$WORK/$1/openssl/lib/libcrypto.a" \
        -DUSE_APPLE_SECTRUST=ON -DCURL_DISABLE_CA_SEARCH=ON -DCURL_DISABLE_OPENSSL_AUTO_LOAD_CONFIG=ON \
        -DUSE_NGHTTP2=ON -DNGHTTP2_USE_STATIC_LIBS=ON \
        -DNGHTTP2_INCLUDE_DIR="$WORK/$1/nghttp2/include" \
        -DNGHTTP2_LIBRARY="$WORK/$1/nghttp2/lib/libnghttp2.a" \
        -DCURL_ZLIB=ON -DCURL_USE_LIBPSL=OFF -DUSE_LIBIDN2=OFF \
        -DCURL_BROTLI=OFF -DCURL_ZSTD=OFF -DCURL_USE_LIBSSH2=OFF -DCURL_USE_GSSAPI=OFF \
        -DCURL_DISABLE_DICT=ON -DCURL_DISABLE_FILE=ON -DCURL_DISABLE_FTP=ON -DCURL_DISABLE_GOPHER=ON \
        -DCURL_DISABLE_IMAP=ON -DCURL_DISABLE_IPFS=ON -DCURL_DISABLE_LDAP=ON -DCURL_DISABLE_LDAPS=ON \
        -DCURL_DISABLE_MQTT=ON -DCURL_DISABLE_POP3=ON -DCURL_DISABLE_RTSP=ON -DCURL_DISABLE_SMTP=ON \
        -DCURL_DISABLE_TELNET=ON -DCURL_DISABLE_TFTP=ON -DCURL_DISABLE_NETRC=ON \
        -DCURL_DISABLE_KERBEROS_AUTH=ON -DCURL_DISABLE_NEGOTIATE_AUTH=ON >/dev/null
    # curl quietly turns HTTP/2 off when it cannot find nghttp2
    grep -q '^#define USE_NGHTTP2 1' "$dir/lib/curl_config.h" || { echo "curl: nghttp2 not found" >&2; exit 1; }
    # without SecTrust nothing is trusted: OpenSSL has no CA certificates here
    grep -q '^#define USE_APPLE_SECTRUST 1' "$dir/lib/curl_config.h" || { echo "curl: Apple SecTrust disabled" >&2; exit 1; }
    # Gabriel's WebSockets need curl's (gab_ws_open)
    ! grep -q '^#define CURL_DISABLE_WEBSOCKETS 1' "$dir/lib/curl_config.h" || { echo "curl: WebSockets disabled" >&2; exit 1; }
    cmake --build "$dir" -j"$JOBS" >/dev/null
    cmake --install "$dir" >/dev/null
}

# Makes every symbol of a static library private extern: the app still links
# it, but does not export it. Apple's private libboringssl, libcurl and
# libapple_nghttp2 use the same names (_OPENSSL_cleanse, _BIO_s_socket, ...),
# and App Review flags such names as non-public symbols. ld -r also covers the
# assembly in OpenSSL, which -fvisibility=hidden would not.
hide_symbols() { # in.a out.a
    objs=$(mktemp -d "$WORK/hide.XXXXXX")
    [ -z "$(ar -t "$1" | grep -v '^__.SYMDEF' | sort | uniq -d)" ] || { echo "$1: duplicate members" >&2; exit 1; }
    (cd "$objs" && ar -x "$1" && rm -f __.SYMDEF*)
    for o in "$objs"/*.o; do
        ld -r -keep_private_externs -exported_symbols_list /dev/null "$o" -o "$o.hidden"
        mv "$o.hidden" "$o"
    done
    rm -f "$2" && libtool -static -o "$2" "$objs"/*.o 2>/dev/null
    rm -rf "$objs"
}

echo "$SLICES" | while read -r slice arch target sdk minflag system; do
    [ -n "$slice" ] || continue
    minversion=${minflag#*=}
    echo "==> $slice: OpenSSL"
    build_openssl "$slice" "$target" "$sdk" "$minflag"
    echo "==> $slice: nghttp2"
    build_nghttp2 "$slice" "$sdk" "$minversion" "$system" "$arch"
    echo "==> $slice: curl"
    build_curl "$slice" "$sdk" "$minversion" "$system" "$arch"
    libtool -static -o "$WORK/$slice/libopenssl.a" "$WORK/$slice/openssl/lib/libssl.a" \
        "$WORK/$slice/openssl/lib/libcrypto.a" 2>/dev/null
    echo "==> $slice: hiding symbols"
    mkdir -p "$WORK/$slice/hidden"
    hide_symbols "$WORK/$slice/libopenssl.a" "$WORK/$slice/hidden/libopenssl.a"
    hide_symbols "$WORK/$slice/nghttp2/lib/libnghttp2.a" "$WORK/$slice/hidden/libnghttp2.a"
    hide_symbols "$WORK/$slice/curl/lib/libcurl.a" "$WORK/$slice/hidden/libcurl.a"
done

echo "$FAT" | while read -r slice a b; do
    [ -n "$slice" ] || continue
    echo "==> $slice: lipo $a + $b"
    # one set of headers serves both architectures, so they must not differ
    for lib in openssl nghttp2 curl; do
        diff -r "$WORK/$a/$lib/include" "$WORK/$b/$lib/include" >/dev/null ||
            { echo "$lib headers differ between $a and $b" >&2; exit 1; }
    done
    mkdir -p "$WORK/$slice/hidden"
    for lib in libopenssl libnghttp2 libcurl; do
        lipo -create "$WORK/$a/hidden/$lib.a" "$WORK/$b/hidden/$lib.a" -output "$WORK/$slice/hidden/$lib.a"
    done
done

echo "==> xcframeworks"
rm -rf "$OUT" && mkdir -p "$OUT"
ssl_args="" h2_args="" curl_args=""
# xcframework slice : the build whose headers it ships (identical for both archs, checked above)
for pair in ios:ios sim:sim-arm64 macos:macos-arm64; do
    lib=$WORK/${pair%%:*}/hidden include=$WORK/${pair#*:}
    ssl_args="$ssl_args -library $lib/libopenssl.a -headers $include/openssl/include"
    h2_args="$h2_args -library $lib/libnghttp2.a -headers $include/nghttp2/include"
    curl_args="$curl_args -library $lib/libcurl.a -headers $include/curl/include"
done
# shellcheck disable=SC2086
xcodebuild -create-xcframework $ssl_args -output "$OUT/COpenSSL.xcframework" >/dev/null
# shellcheck disable=SC2086
xcodebuild -create-xcframework $h2_args -output "$OUT/CNghttp2.xcframework" >/dev/null
# shellcheck disable=SC2086
xcodebuild -create-xcframework $curl_args -output "$OUT/CCurl.xcframework" >/dev/null
cp "$ROOT/deps.lock" "$OUT/deps.lock"
# Package.swift uses Artifacts/ when it exists, but SwiftPM caches the evaluated
# manifest by its content: clear that cache so the next build sees Artifacts/
(cd "$ROOT" && swift package purge-cache >/dev/null 2>&1) || true
echo "Built from:" && grep -v '^#' "$ROOT/deps.lock"
