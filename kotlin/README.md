# Gabriel for Kotlin Multiplatform (experimental)

A Ktor client engine on Gabriel's C core: the same libcurl, OpenSSL, HTTP/2 and HTTP/3 on
every platform. Not published, and the API can change.

```kotlin
val client = HttpClient(Gabriel) {
    engine { httpVersion = GabrielHttpVersion.Http3 }
}
```

| Target | How it calls the core | State |
|---|---|---|
| iosArm64, iosSimulatorArm64, macosArm64 | cinterop | tests pass on the simulator and macOS; iosArm64 is not run on a device yet |
| Android | JNI (`src/c/gabriel_jni.c`) | the JNI layer is tested on a desktop JVM; the Android build is not there yet |

It needs iOS 17 or macOS 14, as Gabriel does.

## Build and test

```sh
scripts/build-deps.sh                  # in the repository root, once: curl, OpenSSL, ...
kotlin/scripts/build-apple.sh "$JAVA_HOME"
cd kotlin
./gradlew :gabriel-ktor:jvmTest :gabriel-ktor:macosArm64Test :gabriel-ktor:iosSimulatorArm64Test
```

`GABRIEL_ONLINE=1` adds the tests against real servers. On iOS they need a booted simulator:
`-Pgabriel.simulator=<udid>`.

## What differs from other engines

- Ktor follows redirects and limits the time of a request; the core does neither here
- gzip and deflate are always decoded, and the response then has no Content-Encoding or Content-Length
- A streamed request body is not sent again when the connection is lost: the request fails
- WebSockets have no backpressure, and a message can have up to 16 MiB
- No proxy
- Nothing watches the network yet: call `GabrielEngine.resetConnections()` when it changes
