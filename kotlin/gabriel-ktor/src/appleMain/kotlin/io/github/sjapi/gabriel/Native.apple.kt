@file:OptIn(ExperimentalForeignApi::class)

package io.github.sjapi.gabriel

import cnames.structs.gab_client
import io.github.sjapi.gabriel.c.*
import kotlinx.cinterop.*
import platform.posix.size_t

private typealias ClientPointer = CPointer<gab_client>

private fun pointer(handle: Long): ClientPointer = handle.toCPointer()!!

private fun bytes(data: COpaquePointer?, length: size_t): ByteArray =
    if (length == 0UL) ByteArray(0) else data!!.readBytes(length.toInt())

private fun text(value: CPointer<ByteVar>?): ByteArray? = value?.toKString()?.encodeToByteArray()

private fun fields(response: CPointer<gab_response>): ByteArray {
    val r = response.pointed
    val parts = ArrayList<ByteArray>()
    for (i in 0 until r.header_count.toInt()) {
        val header = r.headers!![i]
        for (field in listOf(header.name!!, header.value!!)) {
            var n = 0
            while (field[n] != 0.toByte()) n++
            parts += field.readBytes(n + 1) // with its NUL
        }
    }
    val all = ByteArray(parts.sumOf { it.size })
    var at = 0
    for (part in parts) {
        part.copyInto(all, at)
        at += part.size
    }
    return all
}

/* The context of each request is a StableRef to its listener, let go in on_complete or on_close,
 * which the core calls exactly once. */
private fun http(context: COpaquePointer?) = context!!.asStableRef<NativeListener>()
private fun socket(context: COpaquePointer?) = context!!.asStableRef<NativeSocketListener>()

private val onResponse = staticCFunction { context: COpaquePointer?, response: CPointer<gab_response>? ->
    val r = response!!.pointed
    http(context).get().onResponse(r.status, r.http_version, fields(response))
}
private val onData = staticCFunction { context: COpaquePointer?, data: COpaquePointer?, length: size_t ->
    http(context).get().onData(bytes(data, length))
}
private val onBodyWanted = staticCFunction { context: COpaquePointer?, task: gab_task, offset: ULong ->
    http(context).get().onBodyWanted(task.toLong(), offset.toLong())
}
private val onComplete =
    staticCFunction { context: COpaquePointer?, error: gab_error, message: CPointer<ByteVar>?, _: CPointer<gab_metrics>? ->
        val ref = http(context)
        ref.get().onComplete(error.toInt(), text(message))
        ref.dispose()
    }
private val onOpen = staticCFunction { context: COpaquePointer?, response: CPointer<gab_response>? ->
    val r = response!!.pointed
    socket(context).get().onOpen(r.status, r.http_version, fields(response))
}
private val onMessage =
    staticCFunction { context: COpaquePointer?, type: gab_ws_type, data: COpaquePointer?, length: size_t ->
        socket(context).get().onMessage(type == GAB_WS_TEXT, bytes(data, length))
    }
private val onClose =
    staticCFunction { context: COpaquePointer?, error: gab_error, code: Int, reason: CPointer<ByteVar>? ->
        val ref = socket(context)
        ref.get().onClose(error.toInt(), code, text(reason))
        ref.dispose()
    }

internal actual object Native {
    actual fun create(settings: NativeSettings): Long = memScoped {
        val config = gab_config_default().getPointer(this).pointed
        config.ca_file = settings.caFile?.cstr?.ptr
        config.pinned_public_key = settings.pins?.cstr?.ptr
        config.connect_timeout = settings.connectTimeout
        config.max_connections_per_host = settings.maxConnectionsPerHost.toUInt()
        config.http_version = settings.httpVersion.toUInt()
        config.ws_ping_interval = settings.pingInterval
        gab_client_create(config.ptr).toLong()
    }

    actual fun destroy(client: Long): Unit = gab_client_destroy(pointer(client))

    private fun MemScope.setHeaders(request: gab_request, headers: ByteArray) {
        val count = headers.count { it == 0.toByte() } / 2
        if (count == 0) return
        val copy = allocArrayOf(headers)
        val list = allocArray<gab_header>(count)
        var at = 0
        fun next(): CPointer<ByteVar> {
            val field = (copy + at)!!
            while (headers[at] != 0.toByte()) at++
            at++
            return field
        }
        for (i in 0 until count) {
            list[i].name = next()
            list[i].value = next()
        }
        request.headers = list
        request.header_count = count.toULong()
    }

    actual fun start(
        client: Long,
        method: String,
        url: String,
        headers: ByteArray,
        body: ByteArray?,
        streamed: Boolean,
        length: Long,
        listener: NativeListener,
    ): Long = memScoped {
        val request = alloc<gab_request>()
        request.method = method.cstr.ptr
        request.url = url.cstr.ptr
        request.body_stream = streamed
        request.body_length = if (streamed) length.toULong() else (body?.size ?: 0).toULong()
        request.timeout = 0.0 // Ktor's HttpTimeout cancels the call
        request.max_redirects = 0u // Ktor's HttpRedirect follows them
        val ref = StableRef.create(listener)
        val callbacks = alloc<gab_callbacks>()
        callbacks.context = ref.asCPointer()
        callbacks.on_response = onResponse
        callbacks.on_data = onData
        callbacks.on_complete = onComplete
        callbacks.on_body_wanted = onBodyWanted
        setHeaders(request, headers)
        val task = if (body == null || body.isEmpty()) {
            gab_client_start(pointer(client), request.ptr, callbacks.ptr)
        } else {
            body.usePinned { pinned ->
                request.body = pinned.addressOf(0)
                gab_client_start(pointer(client), request.ptr, callbacks.ptr)
            }
        }
        if (task == 0UL) ref.dispose()
        task.toLong()
    }

    actual fun writeBody(client: Long, task: Long, offset: Long, data: ByteArray, length: Int): Boolean =
        if (length == 0) {
            gab_client_write_body(pointer(client), task.toULong(), offset.toULong(), null, 0u)
        } else {
            data.usePinned {
                gab_client_write_body(pointer(client), task.toULong(), offset.toULong(), it.addressOf(0), length.toULong())
            }
        }

    actual fun endBody(client: Long, task: Long, offset: Long): Boolean =
        gab_client_end_body(pointer(client), task.toULong(), offset.toULong(), null, 0u)

    actual fun cancel(client: Long, task: Long): Boolean = gab_client_cancel(pointer(client), task.toULong())
    actual fun pause(client: Long, task: Long, paused: Boolean): Boolean =
        gab_client_pause_response(pointer(client), task.toULong(), paused)

    actual fun resetConnections(client: Long): Unit = gab_client_reset_connections(pointer(client))

    actual fun openSocket(client: Long, url: String, headers: ByteArray, listener: NativeSocketListener): Long =
        memScoped {
            val request = alloc<gab_request>()
            request.url = url.cstr.ptr
            val ref = StableRef.create(listener)
            val callbacks = alloc<gab_ws_callbacks>()
            callbacks.context = ref.asCPointer()
            callbacks.on_open = onOpen
            callbacks.on_message = onMessage
            callbacks.on_close = onClose
            setHeaders(request, headers)
            val task = gab_ws_open(pointer(client), request.ptr, callbacks.ptr)
            if (task == 0UL) ref.dispose()
            task.toLong()
        }

    actual fun sendMessage(client: Long, socket: Long, text: Boolean, data: ByteArray): Boolean {
        val type = if (text) GAB_WS_TEXT else GAB_WS_BINARY
        if (data.isEmpty()) return gab_ws_send(pointer(client), socket.toULong(), type, null, 0u)
        return data.usePinned { gab_ws_send(pointer(client), socket.toULong(), type, it.addressOf(0), data.size.toULong()) }
    }

    actual fun closeSocket(client: Long, socket: Long, code: Int, reason: String): Boolean =
        gab_ws_close(pointer(client), socket.toULong(), code, reason)
}

internal actual fun nativeVersion(): String = gab_version()!!.toKString()

/** The core asks Apple's SecTrust. */
internal actual fun systemCaFile(): String? = null
