@file:OptIn(InternalAPI::class)

package io.github.sjapi.gabriel

import io.ktor.utils.io.InternalAPI
import io.ktor.utils.io.locks.SynchronizedObject
import io.ktor.utils.io.locks.synchronized
import kotlinx.coroutines.CompletableDeferred

/**
 * A gab_client that is safe to call at any time: after [destroy] every call is refused, and
 * [destroy] waits for the calls already inside the C code.
 */
internal class NativeClient(settings: NativeSettings) {
    private val lock = SynchronizedObject()
    private val handle = Native.create(settings)
    private var closed = false
    private var calls = 0
    private val idle = CompletableDeferred<Unit>()

    init {
        check(handle != 0L) { "Gabriel could not start a client: check caFile and pinnedPublicKeys" }
    }

    private inline fun <T> call(refused: T, block: (Long) -> T): T {
        synchronized(lock) {
            if (closed) return refused
            calls++
        }
        try {
            return block(handle)
        } finally {
            synchronized(lock) {
                calls--
                if (closed && calls == 0) idle.complete(Unit)
            }
        }
    }

    fun start(
        method: String,
        url: String,
        headers: ByteArray,
        body: ByteArray?,
        streamed: Boolean,
        length: Long,
        listener: NativeListener,
    ): Long = call(0L) { Native.start(it, method, url, headers, body, streamed, length, listener) }

    fun writeBody(task: Long, offset: Long, data: ByteArray, length: Int): Boolean =
        call(false) { Native.writeBody(it, task, offset, data, length) }

    fun endBody(task: Long, offset: Long): Boolean = call(false) { Native.endBody(it, task, offset) }
    fun cancel(task: Long): Boolean = call(false) { Native.cancel(it, task) }
    fun pause(task: Long, paused: Boolean): Boolean = call(false) { Native.pause(it, task, paused) }
    fun resetConnections(): Unit = call(Unit) { Native.resetConnections(it) }
    fun openSocket(url: String, headers: ByteArray, listener: NativeSocketListener): Long =
        call(0L) { Native.openSocket(it, url, headers, listener) }

    fun sendMessage(socket: Long, text: Boolean, data: ByteArray): Boolean =
        call(false) { Native.sendMessage(it, socket, text, data) }

    fun closeSocket(socket: Long, code: Int, reason: String): Boolean =
        call(false) { Native.closeSocket(it, socket, code, reason) }

    /** Ends what still runs. Blocks until the network thread has stopped: not for that thread. */
    suspend fun destroy() {
        val wait = synchronized(lock) {
            if (closed) return
            closed = true
            calls > 0
        }
        if (wait) idle.await()
        Native.destroy(handle)
    }
}
