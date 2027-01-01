package io.github.sjapi.gabriel

import java.io.File
import java.security.KeyStore
import java.util.Base64
import javax.net.ssl.TrustManagerFactory
import javax.net.ssl.X509TrustManager

/** gabriel_jni.c, which names this class and the two listener interfaces. */
internal object Jni {
    init {
        loadNative()
    }

    @JvmStatic external fun create(caFile: ByteArray?, pins: ByteArray?, connectTimeout: Double, maxConnections: Int, httpVersion: Int, pingInterval: Double): Long
    @JvmStatic external fun destroy(client: Long)
    @JvmStatic external fun start(client: Long, method: ByteArray, url: ByteArray, headers: ByteArray, body: ByteArray?, streamed: Boolean, length: Long, listener: NativeListener): Long
    @JvmStatic external fun writeBody(client: Long, task: Long, offset: Long, data: ByteArray, length: Int): Boolean
    @JvmStatic external fun endBody(client: Long, task: Long, offset: Long): Boolean
    @JvmStatic external fun cancel(client: Long, task: Long): Boolean
    @JvmStatic external fun pause(client: Long, task: Long, paused: Boolean): Boolean
    @JvmStatic external fun resetConnections(client: Long)
    @JvmStatic external fun openSocket(client: Long, url: ByteArray, headers: ByteArray, listener: NativeSocketListener): Long
    @JvmStatic external fun sendMessage(client: Long, socket: Long, text: Boolean, data: ByteArray): Boolean
    @JvmStatic external fun closeSocket(client: Long, socket: Long, code: Int, reason: ByteArray): Boolean
    @JvmStatic external fun version(): ByteArray
}

internal expect fun loadNative()

internal actual object Native {
    private fun text(value: String): ByteArray {
        require('\u0000' !in value) { "NUL character in \"$value\"" }
        return value.encodeToByteArray()
    }

    actual fun create(settings: NativeSettings): Long = Jni.create(
        settings.caFile?.let(::text), settings.pins?.let(::text), settings.connectTimeout,
        settings.maxConnectionsPerHost, settings.httpVersion, settings.pingInterval,
    )

    actual fun destroy(client: Long): Unit = Jni.destroy(client)
    actual fun start(
        client: Long,
        method: String,
        url: String,
        headers: ByteArray,
        body: ByteArray?,
        streamed: Boolean,
        length: Long,
        listener: NativeListener,
    ): Long = Jni.start(client, text(method), text(url), headers, body, streamed, length, listener)

    actual fun writeBody(client: Long, task: Long, offset: Long, data: ByteArray, length: Int): Boolean =
        Jni.writeBody(client, task, offset, data, length)

    actual fun endBody(client: Long, task: Long, offset: Long): Boolean = Jni.endBody(client, task, offset)
    actual fun cancel(client: Long, task: Long): Boolean = Jni.cancel(client, task)
    actual fun pause(client: Long, task: Long, paused: Boolean): Boolean = Jni.pause(client, task, paused)
    actual fun resetConnections(client: Long): Unit = Jni.resetConnections(client)
    actual fun openSocket(client: Long, url: String, headers: ByteArray, listener: NativeSocketListener): Long =
        Jni.openSocket(client, text(url), headers, listener)

    actual fun sendMessage(client: Long, socket: Long, text: Boolean, data: ByteArray): Boolean =
        Jni.sendMessage(client, socket, text, data)

    actual fun closeSocket(client: Long, socket: Long, code: Int, reason: String): Boolean =
        Jni.closeSocket(client, socket, code, text(reason.replace("\u0000", "")))
}

internal actual fun nativeVersion(): String = Jni.version().decodeToString()

/**
 * The roots the system trusts, as the PEM file that OpenSSL reads. On Android the default
 * trust manager follows the app's network security config, but only its default part: rules
 * for single domains do not count. java.io.tmpdir is the app's own cache directory there.
 */
internal actual fun systemCaFile(): String? = systemRoots

private val systemRoots: String by lazy {
    val factory = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm())
    factory.init(null as KeyStore?)
    val roots = factory.trustManagers.filterIsInstance<X509TrustManager>().flatMap { it.acceptedIssuers.toList() }
    check(roots.isNotEmpty()) { "The system trusts no certificate" }
    val encoder = Base64.getMimeEncoder(64, "\n".toByteArray())
    val file = File.createTempFile("gabriel-roots", ".pem")
    file.deleteOnExit()
    file.bufferedWriter().use { out ->
        for (root in roots) {
            out.write("-----BEGIN CERTIFICATE-----\n${encoder.encodeToString(root.encoded)}\n-----END CERTIFICATE-----\n")
        }
    }
    file.path
}
