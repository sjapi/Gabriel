#!/bin/sh
# Builds static OpenSSL, nghttp2 (HTTP/2), ngtcp2 + nghttp3 (QUIC and HTTP/3)
# and libcurl from the pinned sources in Vendor/ and packages them as
# Artifacts/COpenSSL.xcframework, Artifacts/CNghttp2.xcframework,
# Artifacts/CNgtcp2.xcframework (ngtcp2 with its OpenSSL crypto helper),
# Artifacts/CNghttp3.xcframework and Artifacts/CCurl.xcframework, plus
# Artifacts/CCurlNoHTTP3.xcframework (curl without HTTP/3, for the NoHTTP3 trait).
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

# The libraries are built for size: -Os (MinSizeRel in cmake) instead of -O3, and
# without the parts that Gabriel does not use. OpenSSL keeps TLS 1.2 and 1.3,
# X.509, RSA, ECDSA, Ed25519, ECDHE (X25519, P-256, P-384, P-521), AES, ChaCha20-Poly1305,
# SHA-1/2/3 and ML-KEM.
# no-quic only removes OpenSSL's own QUIC stack: ngtcp2 needs the QUIC TLS API, which stays.
# no-dh removes finite-field DHE (the TLS 1.2 DHE-RSA suites and the TLS 1.3 ffdhe
# groups): servers offer ECDHE as well, since Chrome and Firefox stopped offering DHE
# years ago and Apple's App Transport Security requires ECDHE. no-cmac: neither TLS nor QUIC uses CMAC.
# no-filenames drops source file names from the error queue; the error texts stay.
OPENSSL_OFF="
no-sm2 no-sm3 no-sm4
no-aria no-bf no-blake2 no-camellia no-cast no-des no-idea no-md4 no-mdc2 no-rc2 no-rc4
no-rmd160 no-seed no-siphash no-whirlpool no-gost no-ocb no-siv
no-dtls no-tls1 no-tls1_1 no-comp no-srp no-psk no-nextprotoneg no-srtp
no-ocsp no-cms no-ts no-ct no-cmp no-http no-rfc3779 no-ui-console
no-ml-dsa no-slh-dsa no-dsa no-dh no-ec2m no-cmac
no-argon2 no-scrypt no-sshkdf no-sskdf no-x942kdf no-x963kdf no-kbkdf no-krb5kdf
no-ikev2kdf no-pvkkdf no-snmpkdf no-srtpkdf
no-ech no-ssl-trace no-unstable-qlog no-thread-pool no-default-thread-pool
no-secure-memory no-multiblock no-integrity-only-ciphers no-autoload-config no-filenames
no-legacy no-deprecated no-quic
"

command -v cmake >/dev/null || { echo "cmake is required: brew install cmake" >&2; exit 1; }
# each source must be at its pin in deps.lock: a submodule left at an older commit
# (git pull does not move it, as .gitmodules sets update = none) would be built as is
for lib in curl openssl nghttp2 ngtcp2 nghttp3; do
    pin=$(awk -v l="$lib" '$1 == l {print $3}' "$ROOT/deps.lock")
    [ "$(git -C "$ROOT/Vendor/$lib" rev-parse HEAD 2>/dev/null)" = "$pin" ] ||
        git -C "$ROOT" submodule update --init --checkout --depth 1 "Vendor/$lib"
    [ "$(git -C "$ROOT/Vendor/$lib" rev-parse HEAD 2>/dev/null)" = "$pin" ] ||
        { echo "Vendor/$lib is not at its pin $pin in deps.lock" >&2; exit 1; }
done
# nghttp3 compiles its own submodule (the structured field parser), at the commit nghttp3 records
pin=$(git -C "$ROOT/Vendor/nghttp3" rev-parse HEAD:lib/sfparse)
[ "$(git -C "$ROOT/Vendor/nghttp3/lib/sfparse" rev-parse HEAD 2>/dev/null)" = "$pin" ] ||
    git -C "$ROOT/Vendor/nghttp3" submodule update --init --checkout --depth 1 lib/sfparse
[ "$(git -C "$ROOT/Vendor/nghttp3/lib/sfparse" rev-parse HEAD 2>/dev/null)" = "$pin" ] ||
    { echo "Vendor/nghttp3/lib/sfparse is not at the commit nghttp3 records, $pin" >&2; exit 1; }

# Each build below is skipped when its result exists, so .build-deps from other pins or
# another version of this script would be reused as is (a curl without HTTP/3, say).
# A stamp per library decides: its pin, the pins of the libraries it is built on
# and this script. When the stamp differs, that library is built again; the others
# are reused. curl is built on all four others, ngtcp2 on OpenSSL.
built_on() {
    case $1 in
    curl) echo openssl nghttp2 ngtcp2 nghttp3 curl ;;
    curl-noh3) echo openssl nghttp2 curl ;;
    ngtcp2) echo openssl ngtcp2 ;;
    *) echo "$1" ;;
    esac
}
mkdir -p "$WORK"
rm -f "$WORK/stamp" # one stamp for everything, before 0.2.0
script=$(shasum -a 256 "$ROOT/scripts/build-deps.sh" | cut -d' ' -f1)
for lib in openssl nghttp2 nghttp3 ngtcp2 curl curl-noh3; do
    stamp=$({ echo "$script"; for dep in $(built_on "$lib"); do grep "^$dep " "$ROOT/deps.lock"; done; echo "$lib"; } |
        shasum -a 256 | cut -d' ' -f1)
    [ "$(cat "$WORK/$lib.stamp" 2>/dev/null)" = "$stamp" ] && continue
    ls -d "$WORK"/*/"$lib" >/dev/null 2>&1 && echo "==> $lib: its pin or build-deps.sh changed, building it again"
    rm -rf "$WORK"/*/"$lib" "$WORK"/*/"$lib"-build
    echo "$stamp" > "$WORK/$lib.stamp"
done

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
        # CFLAGS replaces the target's -O3 and comes after the target's own flags, so our
        # minimum OS wins (Configure refuses a loose compiler flag next to CFLAGS=)
        # shellcheck disable=SC2086
        perl "$ROOT/Vendor/openssl/Configure" "$2" --prefix="$prefix" --libdir=lib \
            no-shared no-tests no-apps no-docs no-module no-dso $OPENSSL_OFF CFLAGS="-Os $4" >/dev/null
        make -j"$JOBS" build_libs >/dev/null
        make install_dev >/dev/null
    )
}

build_nghttp2() { # slice sdk minversion system arch
    prefix=$WORK/$1/nghttp2
    [ -f "$prefix/lib/libnghttp2.a" ] && return
    dir=$WORK/$1/nghttp2-build
    rm -rf "$dir"
    cmake -S "$ROOT/Vendor/nghttp2" -B "$dir" -DCMAKE_BUILD_TYPE=MinSizeRel \
        -DCMAKE_SYSTEM_NAME="$4" -DCMAKE_OSX_SYSROOT="$2" -DCMAKE_OSX_ARCHITECTURES="$5" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$3" -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib \
        -DENABLE_LIB_ONLY=ON -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON -DBUILD_TESTING=OFF \
        -DENABLE_DOC=OFF -DENABLE_FAILMALLOC=OFF >/dev/null
    cmake --build "$dir" -j"$JOBS" >/dev/null
    cmake --install "$dir" >/dev/null
}

build_nghttp3() { # slice sdk minversion system arch
    prefix=$WORK/$1/nghttp3
    [ -f "$prefix/lib/libnghttp3.a" ] && return
    dir=$WORK/$1/nghttp3-build
    rm -rf "$dir"
    cmake -S "$ROOT/Vendor/nghttp3" -B "$dir" -DCMAKE_BUILD_TYPE=MinSizeRel \
        -DCMAKE_SYSTEM_NAME="$4" -DCMAKE_OSX_SYSROOT="$2" -DCMAKE_OSX_ARCHITECTURES="$5" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$3" -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib \
        -DENABLE_LIB_ONLY=ON -DENABLE_SHARED_LIB=OFF -DENABLE_STATIC_LIB=ON -DBUILD_TESTING=OFF >/dev/null
    cmake --build "$dir" -j"$JOBS" >/dev/null
    cmake --install "$dir" >/dev/null
}

# ngtcp2 with libngtcp2_crypto_ossl: OpenSSL's own QUIC TLS API (3.5+), no fork
build_ngtcp2() { # slice sdk minversion system arch
    prefix=$WORK/$1/ngtcp2
    [ -f "$prefix/lib/libngtcp2_crypto_ossl.a" ] && return
    dir=$WORK/$1/ngtcp2-build
    rm -rf "$dir"
    cmake -S "$ROOT/Vendor/ngtcp2" -B "$dir" -DCMAKE_BUILD_TYPE=MinSizeRel \
        -DCMAKE_SYSTEM_NAME="$4" -DCMAKE_OSX_SYSROOT="$2" -DCMAKE_OSX_ARCHITECTURES="$5" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$3" -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib \
        -DENABLE_LIB_ONLY=ON -DENABLE_SHARED_LIB=OFF -DENABLE_STATIC_LIB=ON -DBUILD_TESTING=OFF \
        -DENABLE_OPENSSL=ON -DOPENSSL_USE_STATIC_LIBS=ON \
        -DOPENSSL_INCLUDE_DIR="$WORK/$1/openssl/include" \
        -DOPENSSL_SSL_LIBRARY="$WORK/$1/openssl/lib/libssl.a" \
        -DOPENSSL_CRYPTO_LIBRARY="$WORK/$1/openssl/lib/libcrypto.a" >/dev/null
    cmake --build "$dir" -j"$JOBS" >/dev/null
    cmake --install "$dir" >/dev/null
    [ -f "$prefix/lib/libngtcp2_crypto_ossl.a" ] || { echo "ngtcp2: OpenSSL QUIC crypto helper not built" >&2; exit 1; }
}

# build_curl ... noh3: the same curl without HTTP/3 (no ngtcp2, no nghttp3), for apps that
# turn the package trait HTTP3 off (Package.swift: CCurlNoHTTP3)
build_curl() { # slice sdk minversion system arch [noh3]
    name=curl${6:+-$6}
    prefix=$WORK/$1/$name
    [ -f "$prefix/lib/libcurl.a" ] && return
    dir=$WORK/$1/$name-build
    if [ "${6:-}" = noh3 ]; then
        h3="-DUSE_NGTCP2=OFF"
    else
        h3="-DUSE_NGTCP2=ON -DNGTCP2_USE_STATIC_LIBS=ON -DNGHTTP3_USE_STATIC_LIBS=ON
            -DNGTCP2_INCLUDE_DIR=$WORK/$1/ngtcp2/include -DNGTCP2_LIBRARY=$WORK/$1/ngtcp2/lib/libngtcp2.a
            -DNGTCP2_CRYPTO_OSSL_LIBRARY=$WORK/$1/ngtcp2/lib/libngtcp2_crypto_ossl.a
            -DNGHTTP3_INCLUDE_DIR=$WORK/$1/nghttp3/include -DNGHTTP3_LIBRARY=$WORK/$1/nghttp3/lib/libnghttp3.a"
    fi
    rm -rf "$dir"
    cmake -S "$ROOT/Vendor/curl" -B "$dir" -DCMAKE_BUILD_TYPE=MinSizeRel \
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
        $h3 \
        -DCURL_ZLIB=ON -DCURL_USE_LIBPSL=OFF -DUSE_LIBIDN2=OFF \
        -DCURL_BROTLI=OFF -DCURL_ZSTD=OFF -DCURL_USE_LIBSSH2=OFF -DCURL_USE_GSSAPI=OFF \
        -DCURL_DISABLE_DICT=ON -DCURL_DISABLE_FILE=ON -DCURL_DISABLE_FTP=ON -DCURL_DISABLE_GOPHER=ON \
        -DCURL_DISABLE_IMAP=ON -DCURL_DISABLE_IPFS=ON -DCURL_DISABLE_LDAP=ON -DCURL_DISABLE_LDAPS=ON \
        -DCURL_DISABLE_MQTT=ON -DCURL_DISABLE_POP3=ON -DCURL_DISABLE_RTSP=ON -DCURL_DISABLE_SMTP=ON \
        -DCURL_DISABLE_TELNET=ON -DCURL_DISABLE_TFTP=ON -DCURL_DISABLE_NETRC=ON \
        -DCURL_DISABLE_KERBEROS_AUTH=ON -DCURL_DISABLE_NEGOTIATE_AUTH=ON \
        -DCURL_DISABLE_BASIC_AUTH=ON -DCURL_DISABLE_BEARER_AUTH=ON -DCURL_DISABLE_DIGEST_AUTH=ON \
        -DCURL_DISABLE_AWS=ON -DCURL_DISABLE_COOKIES=ON -DCURL_DISABLE_PROXY=ON \
        -DCURL_DISABLE_ALTSVC=ON -DCURL_DISABLE_HSTS=ON -DCURL_DISABLE_DOH=ON -DCURL_DISABLE_MIME=ON \
        -DCURL_DISABLE_FORM_API=ON -DCURL_DISABLE_GETOPTIONS=ON -DCURL_DISABLE_HEADERS_API=ON \
        -DCURL_DISABLE_PROGRESS_METER=ON -DCURL_DISABLE_LIBCURL_OPTION=ON -DCURL_DISABLE_PARSEDATE=ON \
        -DCURL_DISABLE_SHUFFLE_DNS=ON -DCURL_DISABLE_BINDLOCAL=ON -DCURL_DISABLE_SHA512_256=ON \
        -DENABLE_UNIX_SOCKETS=OFF >/dev/null
    # curl quietly turns HTTP/2 off when it cannot find nghttp2
    grep -q '^#define USE_NGHTTP2 1' "$dir/lib/curl_config.h" || { echo "curl: nghttp2 not found" >&2; exit 1; }
    # HTTP/3: ngtcp2 + nghttp3 on OpenSSL's QUIC API (Gabriel's .http3)
    for def in USE_NGTCP2 USE_NGHTTP3 OPENSSL_QUIC_API2; do
        if [ "${6:-}" = noh3 ]; then
            ! grep -q "^#define $def 1" "$dir/lib/curl_config.h" || { echo "curl-noh3: $def is on" >&2; exit 1; }
        else
            grep -q "^#define $def 1" "$dir/lib/curl_config.h" || { echo "curl: HTTP/3 disabled ($def)" >&2; exit 1; }
        fi
    done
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
    echo "==> $slice: nghttp3"
    build_nghttp3 "$slice" "$sdk" "$minversion" "$system" "$arch"
    echo "==> $slice: ngtcp2"
    build_ngtcp2 "$slice" "$sdk" "$minversion" "$system" "$arch"
    echo "==> $slice: curl"
    build_curl "$slice" "$sdk" "$minversion" "$system" "$arch"
    echo "==> $slice: curl without HTTP/3"
    build_curl "$slice" "$sdk" "$minversion" "$system" "$arch" noh3
    mkdir -p "$WORK/$slice/hidden"
    for lib in openssl nghttp2 ngtcp2 nghttp3 curl curl-noh3; do
        out=$WORK/$slice/hidden/lib$lib.a
        case $lib in
        openssl) set -- "$WORK/$slice/openssl/lib/libcrypto.a" "$WORK/$slice/openssl/lib/libssl.a" ;;
        ngtcp2) set -- "$WORK/$slice/ngtcp2/lib/libngtcp2.a" "$WORK/$slice/ngtcp2/lib/libngtcp2_crypto_ossl.a" ;;
        curl-noh3) set -- "$WORK/$slice/curl-noh3/lib/libcurl.a" ;;
        *) set -- "$WORK/$slice/$lib/lib/lib$lib.a" ;;
        esac
        [ "$out" -nt "$1" ] && continue # hidden after the library was last built
        echo "==> $slice: hiding the symbols of $lib"
        libtool -static -o "$WORK/$slice/lib$lib.a" "$@" 2>/dev/null
        hide_symbols "$WORK/$slice/lib$lib.a" "$out"
    done
done

echo "$FAT" | while read -r slice a b; do
    [ -n "$slice" ] || continue
    echo "==> $slice: lipo $a + $b"
    # one set of headers serves both architectures, so they must not differ
    for lib in openssl nghttp2 ngtcp2 nghttp3 curl curl-noh3; do
        diff -r "$WORK/$a/$lib/include" "$WORK/$b/$lib/include" >/dev/null ||
            { echo "$lib headers differ between $a and $b" >&2; exit 1; }
    done
    mkdir -p "$WORK/$slice/hidden"
    for lib in libopenssl libnghttp2 libngtcp2 libnghttp3 libcurl libcurl-noh3; do
        lipo -create "$WORK/$a/hidden/$lib.a" "$WORK/$b/hidden/$lib.a" -output "$WORK/$slice/hidden/$lib.a"
    done
done

echo "==> xcframeworks"
rm -rf "$OUT" && mkdir -p "$OUT"
ssl_args="" h2_args="" tcp2_args="" h3_args="" curl_args="" curl_noh3_args=""
# xcframework slice : the build whose headers it ships (identical for both archs, checked above)
for pair in ios:ios sim:sim-arm64 macos:macos-arm64; do
    lib=$WORK/${pair%%:*}/hidden include=$WORK/${pair#*:}
    ssl_args="$ssl_args -library $lib/libopenssl.a -headers $include/openssl/include"
    h2_args="$h2_args -library $lib/libnghttp2.a -headers $include/nghttp2/include"
    tcp2_args="$tcp2_args -library $lib/libngtcp2.a -headers $include/ngtcp2/include"
    h3_args="$h3_args -library $lib/libnghttp3.a -headers $include/nghttp3/include"
    curl_args="$curl_args -library $lib/libcurl.a -headers $include/curl/include"
    curl_noh3_args="$curl_noh3_args -library $lib/libcurl-noh3.a -headers $include/curl-noh3/include"
done
# shellcheck disable=SC2086
xcodebuild -create-xcframework $ssl_args -output "$OUT/COpenSSL.xcframework" >/dev/null
# shellcheck disable=SC2086
xcodebuild -create-xcframework $h2_args -output "$OUT/CNghttp2.xcframework" >/dev/null
# shellcheck disable=SC2086
xcodebuild -create-xcframework $tcp2_args -output "$OUT/CNgtcp2.xcframework" >/dev/null
# shellcheck disable=SC2086
xcodebuild -create-xcframework $h3_args -output "$OUT/CNghttp3.xcframework" >/dev/null
# shellcheck disable=SC2086
xcodebuild -create-xcframework $curl_args -output "$OUT/CCurl.xcframework" >/dev/null
# shellcheck disable=SC2086
xcodebuild -create-xcframework $curl_noh3_args -output "$OUT/CCurlNoHTTP3.xcframework" >/dev/null
cp "$ROOT/deps.lock" "$OUT/deps.lock"
# Package.swift uses Artifacts/ when it exists, but SwiftPM caches the evaluated
# manifest by its content: clear that cache so the next build sees Artifacts/
(cd "$ROOT" && swift package purge-cache >/dev/null 2>&1) || true
echo "Built from:" && grep -v '^#' "$ROOT/deps.lock"
