@file:OptIn(InternalAPI::class, InternalCoroutinesApi::class)

package io.github.sjapi.gabriel

import io.ktor.client.plugins.websocket.WebSocketException
import io.ktor.client.plugins.websocket.WebSockets
import io.ktor.client.request.HttpRequestData
import io.ktor.http.HttpHeaders
import io.ktor.utils.io.InternalAPI
import io.ktor.utils.io.locks.SynchronizedObject
import io.ktor.utils.io.locks.synchronized
import io.ktor.websocket.CloseReason
import io.ktor.websocket.DefaultWebSocketSession
import io.ktor.websocket.Frame
import io.ktor.websocket.WebSocketExtension
import io.ktor.websocket.readReason
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.InternalCoroutinesApi
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.channels.SendChannel
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlin.coroutines.CoroutineContext

/** A WebSocket of the core, which answers PINGs and sends its own (the plugin's pingInterval). */
internal class GabrielWebSocketSession(
    private val client: NativeClient,
    private val request: HttpRequestData,
    override val coroutineContext: CoroutineContext,
    plugin: WebSockets,
) : DefaultWebSocketSession, NativeSocketListener {
    private val head = CompletableDeferred<Head>()
    private val received = Channel<Frame>(Channel.UNLIMITED) // the core has no backpressure for sockets
    private val toSend = Channel<Frame>(Channel.BUFFERED)
    private val reason = CompletableDeferred<CloseReason?>()

    private val lock = SynchronizedObject()
    private var socket = 0L
    private var ended = false
    private var cancelled = false

    override val incoming: ReceiveChannel<Frame> get() = received
    override val outgoing: SendChannel<Frame> get() = toSend
    override val closeReason: Deferred<CloseReason?> get() = reason
    override val extensions: List<WebSocketExtension<*>> get() = emptyList()

    override var pingIntervalMillis: Long = plugin.pingIntervalMillis
        set(_) = throw WebSocketException("Set pingInterval in the WebSockets plugin")
    override var timeoutMillis: Long = plugin.pingIntervalMillis
        set(_) = throw WebSocketException("A missing PONG is noticed after pingInterval of the WebSockets plugin")
    override var masking: Boolean
        get() = true
        set(_) = throw WebSocketException("A client always masks its frames")
    override var maxFrameSize: Long
        get() = MAX_MESSAGE
        set(_) = throw WebSocketException("The limit is $MAX_MESSAGE bytes for a message")

    suspend fun open(): Head {
        coroutineContext.job.invokeOnCompletion(onCancelling = true) { cause -> if (cause != null) abort() }
        val id = client.openSocket(request.url.toString(), request.headerFields(WRITTEN_BY_CORE), this)
        if (id == 0L) throw GabrielException(GabrielError.InvalidArgument, "The URL or a header is not valid, or the client is closed")
        val late = synchronized(lock) {
            socket = id
            cancelled && !ended
        }
        if (late) client.cancel(id)
        val opened = head.await()
        launch { send(id) }
        return opened
    }

    private suspend fun send(id: Long) {
        for (frame in toSend) {
            when (frame) {
                is Frame.Text -> client.sendMessage(id, true, frame.data)
                is Frame.Binary -> client.sendMessage(id, false, frame.data)
                is Frame.Close -> {
                    val given = frame.readReason()
                    // the core refuses a code that a client may not send
                    if (!client.closeSocket(id, given?.code?.toInt() ?: 0, given?.message.orEmpty())) client.closeSocket(id, 0, "")
                    toSend.close()
                    return
                }
                is Frame.Ping, is Frame.Pong -> Unit // the core does both
            }
        }
        client.closeSocket(id, 0, "") // outgoing was closed without a Close frame
    }

    override fun start(negotiatedExtensions: List<WebSocketExtension<*>>) {
        require(negotiatedExtensions.isEmpty()) { "Gabriel has no WebSocket extensions" }
    }

    override suspend fun flush() {}

    @Deprecated("Use cancel() instead.", ReplaceWith("cancel()", "kotlinx.coroutines.cancel"), DeprecationLevel.ERROR)
    override fun terminate() {
        coroutineContext.cancel()
    }

    private fun abort() {
        val id = synchronized(lock) {
            cancelled = true
            if (ended) 0L else socket
        }
        if (id != 0L) client.cancel(id)
    }

    /* ---- the network thread ---- */

    override fun onOpen(status: Int, version: Int, headers: ByteArray) {
        head.complete(Head(status, version, headers, decoded = false))
    }

    override fun onMessage(text: Boolean, bytes: ByteArray) {
        received.trySend(if (text) Frame.Text(true, bytes) else Frame.Binary(true, bytes))
    }

    override fun onClose(error: Int, code: Int, reason: ByteArray?) {
        synchronized(lock) { ended = true }
        val text = reason?.decodeToString().orEmpty()
        if (error == 0) {
            val given = if (code == NO_CODE) null else CloseReason(code.toShort(), text)
            this.reason.complete(given)
            received.close()
            toSend.cancel(CancellationException("The WebSocket is closed with code $code"))
            return
        }
        val failure = when (val kind = GabrielError.of(error)) {
            GabrielError.Handshake -> WebSocketException("Handshake exception, expected status code 101 but was $code")
            GabrielError.Cancelled -> CancellationException("The WebSocket was cancelled")
            else -> GabrielException(kind, text)
        }
        head.completeExceptionally(failure)
        this.reason.completeExceptionally(failure)
        received.close(failure)
        toSend.close(failure)
    }

    private companion object {
        const val MAX_MESSAGE = 16L * 1024 * 1024
        const val NO_CODE = 1005
        val WRITTEN_BY_CORE = setOf(
            HttpHeaders.ContentLength, HttpHeaders.TransferEncoding, HttpHeaders.Upgrade, HttpHeaders.Connection,
            HttpHeaders.SecWebSocketKey, HttpHeaders.SecWebSocketVersion, HttpHeaders.SecWebSocketExtensions,
        )
    }
}
