#!/bin/sh
# Builds what the Kotlin module links on a Mac, from Artifacts/ (scripts/build-deps.sh,
# or another copy of it: GABRIEL_ARTIFACTS=<dir>):
#
#   kotlin/build/native/<target>/libgabriel.a      the C core with curl, OpenSSL, ... in one archive
#   kotlin/build/native/<target>/libtestserver.a   the test server (the tests only)
#   kotlin/build/native/jvm/libgabriel_jni.dylib   the JNI layer with both, for tests on this Mac's JVM
#
# usage: build-apple.sh [jdk home, for the JNI part]
set -eu
KOTLIN=$(cd "$(dirname "$0")/.." && pwd)
ROOT=$(cd "$KOTLIN/.." && pwd)
ART=${GABRIEL_ARTIFACTS:-$ROOT/Artifacts}
OUT=$KOTLIN/build/native
JDK=${1:-${JAVA_HOME:-}}
LIBS="CCurl COpenSSL CNghttp2 CNgtcp2 CNghttp3"
[ -d "$ART/CCurl.xcframework" ] || { echo "no $ART: run scripts/build-deps.sh first, or set GABRIEL_ARTIFACTS" >&2; exit 1; }
cmp -s "$ROOT/deps.lock" "$ART/deps.lock" || { echo "$ART was built from other pins than deps.lock" >&2; exit 1; }

build() { # target slice sdk clang-target
    dir=$OUT/$1
    mkdir -p "$dir"
    inc="-I$ROOT/Sources/CGabriel/include -I$ROOT/Tests/GabrielTestSupport/include"
    deps=""
    for lib in $LIBS; do
        slice=$ART/$lib.xcframework/$2
        inc="$inc -I$slice/Headers"
        a=$(ls "$slice"/*.a)
        if lipo -info "$a" | grep -q 'Non-fat'; then cp "$a" "$dir/$lib.a"; else lipo "$a" -thin arm64 -output "$dir/$lib.a"; fi
        deps="$deps $dir/$lib.a"
    done
    cc="xcrun --sdk $3 clang -target $4 -std=c11 -Os -fPIC -Wall -Wextra -Wno-unused-parameter -DGAB_CURL $inc"
    $cc -fvisibility=hidden -c "$ROOT/Sources/CGabriel/gabriel.c" -o "$dir/gabriel.o"
    $cc -c "$ROOT/Tests/GabrielTestSupport/test_server.c" -o "$dir/test_server.o"
    # shellcheck disable=SC2086
    libtool -static -o "$dir/libgabriel.a" "$dir/gabriel.o" $deps 2>/dev/null
    libtool -static -o "$dir/libtestserver.a" "$dir/test_server.o" 2>/dev/null
    if [ "$1" = macosArm64 ] && [ -n "$JDK" ]; then
        mkdir -p "$OUT/jvm"
        # shellcheck disable=SC2086
        $cc -I"$JDK/include" -I"$JDK/include/darwin" -dynamiclib -o "$OUT/jvm/libgabriel_jni.dylib" \
            "$KOTLIN/gabriel-ktor/src/c/gabriel_jni.c" "$KOTLIN/gabriel-ktor/src/c/test_server_jni.c" \
            "$dir/test_server.o" "$dir/gabriel.o" $deps -lz \
            -framework CoreFoundation -framework Security -framework SystemConfiguration
    fi
    rm -f "$dir"/C*.a "$dir"/*.o
    echo "built $1"
}
build iosArm64          ios-arm64                  iphoneos         arm64-apple-ios17.0 & a=$!
build iosSimulatorArm64 ios-arm64_x86_64-simulator iphonesimulator  arm64-apple-ios17.0-simulator & b=$!
build macosArm64        macos-arm64_x86_64         macosx           arm64-apple-macos14.0 & c=$!
wait $a && wait $b && wait $c
