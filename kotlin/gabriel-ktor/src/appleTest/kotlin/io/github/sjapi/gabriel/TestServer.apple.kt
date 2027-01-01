@file:OptIn(ExperimentalForeignApi::class)

package io.github.sjapi.gabriel

import io.github.sjapi.gabriel.testserver.*
import kotlinx.cinterop.ExperimentalForeignApi
import kotlinx.cinterop.toKString
import kotlinx.io.buffered
import kotlinx.io.files.Path
import kotlinx.io.files.SystemFileSystem
import kotlinx.io.readString
import platform.posix.getenv

internal actual class TestServer actual constructor(tls: Boolean) {
    private val server = checkNotNull(
        if (tls) ts_server_start_http3(fixture("server.pem"), fixture("server-key.pem"), false, false) else ts_server_start(null, null),
    ) { "the test server did not start" }

    actual val port: Int get() = ts_server_port(server).toInt()
    actual val endless: Int get() = ts_server_endless_open(server)
    actual val closeCode: Int get() = ts_server_ws_close_code(server)
    actual fun stop() = ts_server_stop(server)
}

internal actual fun fixture(name: String): String = getenv("GABRIEL_FIXTURES")!!.toKString() + "/" + name
internal actual fun readFixture(name: String): String = SystemFileSystem.source(Path(fixture(name))).buffered().readString()
internal actual val online: Boolean get() = getenv("GABRIEL_ONLINE")?.toKString() == "1"
