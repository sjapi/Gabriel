package io.github.sjapi.gabriel

import java.io.File

internal object TestServerJni {
    init {
        Gabriel.version // loads the library, which holds the test server too
    }

    @JvmStatic external fun start(cert: String?, key: String?): Long
    @JvmStatic external fun port(server: Long): Int
    @JvmStatic external fun endless(server: Long): Int
    @JvmStatic external fun closeCode(server: Long): Int
    @JvmStatic external fun stop(server: Long)
}

internal actual class TestServer actual constructor(tls: Boolean) {
    private val server = TestServerJni.start(
        if (tls) fixture("server.pem") else null,
        if (tls) fixture("server-key.pem") else null,
    ).also { check(it != 0L) { "the test server did not start" } }

    actual val port: Int get() = TestServerJni.port(server)
    actual val endless: Int get() = TestServerJni.endless(server)
    actual val closeCode: Int get() = TestServerJni.closeCode(server)
    actual fun stop() = TestServerJni.stop(server)
}

internal actual fun fixture(name: String): String = System.getProperty("gabriel.fixtures") + "/" + name
internal actual fun readFixture(name: String): String = File(fixture(name)).readText()
internal actual val online: Boolean get() = System.getenv("GABRIEL_ONLINE") == "1"
