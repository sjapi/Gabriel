package io.github.sjapi.gabriel

/** Callbacks of one request. They come on the client's network thread and must not block or throw. */
internal interface NativeListener {
    fun onResponse(status: Int, version: Int, headers: ByteArray)
    fun onData(bytes: ByteArray)
    fun onBodyWanted(task: Long, offset: Long)
    fun onComplete(error: Int, message: ByteArray?)
}

/** Callbacks of one WebSocket, on the same thread. */
internal interface NativeSocketListener {
    fun onOpen(status: Int, version: Int, headers: ByteArray)
    fun onMessage(text: Boolean, bytes: ByteArray)
    fun onClose(error: Int, code: Int, reason: ByteArray?)
}

internal class NativeSettings(
    val caFile: String?,
    val pins: String?,
    val connectTimeout: Double,
    val maxConnectionsPerHost: Int,
    val httpVersion: Int,
    val pingInterval: Double,
)

/**
 * The C API. A handle is a gab_client, and using one after [destroy] is a crash: [NativeClient]
 * keeps that from happening. Header lists are "name\0value\0name\0value\0".
 */
internal expect object Native {
    fun create(settings: NativeSettings): Long
    fun destroy(client: Long)
    fun start(
        client: Long,
        method: String,
        url: String,
        headers: ByteArray,
        body: ByteArray?,
        streamed: Boolean,
        length: Long,
        listener: NativeListener,
    ): Long

    fun writeBody(client: Long, task: Long, offset: Long, data: ByteArray, length: Int): Boolean
    fun endBody(client: Long, task: Long, offset: Long): Boolean
    fun cancel(client: Long, task: Long): Boolean
    fun pause(client: Long, task: Long, paused: Boolean): Boolean
    fun resetConnections(client: Long)
    fun openSocket(client: Long, url: String, headers: ByteArray, listener: NativeSocketListener): Long
    fun sendMessage(client: Long, socket: Long, text: Boolean, data: ByteArray): Boolean
    fun closeSocket(client: Long, socket: Long, code: Int, reason: String): Boolean
}

internal expect fun nativeVersion(): String

/** The PEM file to verify servers with, or null when the core asks the system itself (Apple). */
internal expect fun systemCaFile(): String?

internal fun encodeFields(fields: List<String>): ByteArray {
    require(fields.none { '\u0000' in it }) { "A header holds a NUL character" }
    return fields.joinToString("") { it + '\u0000' }.encodeToByteArray()
}

internal fun decodeFields(bytes: ByteArray): List<Pair<String, String>> {
    val pairs = ArrayList<Pair<String, String>>()
    var name: String? = null
    var start = 0
    for (i in bytes.indices) {
        if (bytes[i] != 0.toByte()) continue
        val field = bytes.decodeToString(start, i)
        start = i + 1
        val before = name
        if (before == null) {
            name = field
        } else {
            pairs += before to field
            name = null
        }
    }
    return pairs
}
