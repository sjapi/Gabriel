@file:OptIn(InternalAPI::class, InternalCoroutinesApi::class)

package io.github.sjapi.gabriel

import io.ktor.client.plugins.ConnectTimeoutException
import io.ktor.client.network.sockets.SocketTimeoutException
import io.ktor.client.plugins.SocketTimeoutException
import io.ktor.client.plugins.HttpTimeoutConfig
import io.ktor.client.request.HttpRequestData
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpMethod
import io.ktor.http.content.OutgoingContent
import io.ktor.utils.io.ByteReadChannel
import io.ktor.utils.io.InternalAPI
import io.ktor.utils.io.cancel
import io.ktor.utils.io.locks.SynchronizedObject
import io.ktor.utils.io.locks.synchronized
import io.ktor.utils.io.readAvailable
import io.ktor.utils.io.writeFully
import io.ktor.utils.io.writer
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.InternalCoroutinesApi
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.io.IOException
import kotlin.coroutines.CoroutineContext

/** One request. Backpressure works both ways: see [onData] and [upload]. */
internal class Transfer(
    private val client: NativeClient,
    private val request: HttpRequestData,
    private val context: CoroutineContext,
    timeout: HttpTimeoutConfig?,
) : NativeListener {
    private val scope = CoroutineScope(context)
    private val socketTimeout = timeout?.socketTimeoutMillis
        ?.takeIf { it > 0 && it != HttpTimeoutConfig.INFINITE_TIMEOUT_MS }

    private val head = CompletableDeferred<Head>()
    private val chunks = Channel<ByteArray>(Channel.UNLIMITED) // bounded by pausing, not by the channel
    private val wanted = Channel<Long>(Channel.UNLIMITED)
    private val ticks = Channel<Unit>(Channel.CONFLATED) // the upload moved

    private val lock = SynchronizedObject()
    private var task = 0L
    private var ended = false
    private var cancelled = false
    private var queued = 0
    private var paused = false

    suspend fun start(): Head {
        val content = request.body.unwrapped()
        val bytes = (content as? OutgoingContent.ByteArrayContent)?.bytes()?.takeIf { it.isNotEmpty() }
        val length = content.contentLength
        val streamed = when (content) {
            is OutgoingContent.ReadChannelContent, is OutgoingContent.WriteChannelContent -> length != 0L
            else -> false
        }
        if (streamed && length != null && length < 0) throw IllegalArgumentException("Content-Length is $length")
        val fields = request.headerFields(without = setOf(HttpHeaders.ContentLength, HttpHeaders.TransferEncoding))

        val cancelHandler = context.job.invokeOnCompletion(onCancelling = true) { cause -> if (cause != null) cancel() }
        val id = client.start(
            request.method.value, request.url.toString(), fields, bytes, streamed, if (streamed) length ?: 0 else 0, this,
        )
        if (id == 0L) {
            cancelHandler.dispose()
            throw GabrielException(GabrielError.InvalidArgument, "The URL or a header is not valid, or the client is closed")
        }
        setTask(id)
        if (streamed) scope.launch { upload(content, length) }

        return try {
            awaitHead()
        } catch (cause: SocketTimeoutException) {
            cancel()
            throw cause
        }
    }

    fun body(): ByteReadChannel {
        if (request.method == HttpMethod.Head) return ByteReadChannel.Empty
        val writer = scope.writer {
            while (true) {
                val bytes = nextChunk() ?: break
                taken(bytes.size)
                channel.writeFully(bytes)
                channel.flush()
            }
        }
        // a reader that gives up, or a timeout: the rest need not be downloaded
        writer.job.invokeOnCompletion { cause -> if (cause != null) cancel() }
        return writer.channel
    }

    /* ---- the network thread ---- */

    override fun onResponse(status: Int, version: Int, headers: ByteArray) {
        head.complete(Head(status, version, headers, decoded = request.method != HttpMethod.Head))
    }

    /** A reader slower than the network: the core stops reading this response above [HIGH] bytes. */
    override fun onData(bytes: ByteArray) {
        chunks.trySend(bytes)
        synchronized(lock) {
            queued += bytes.size
            if (queued > HIGH && !paused) {
                paused = true
                client.pause(task, true) // inside the lock: a resume must not overtake it
            }
        }
    }

    private fun taken(size: Int) = synchronized(lock) {
        queued -= size
        if (queued < LOW && paused) {
            paused = false
            client.pause(task, false)
        }
    }

    override fun onBodyWanted(task: Long, offset: Long) {
        setTask(task)
        ticks.trySend(Unit)
        wanted.trySend(offset)
    }

    override fun onComplete(error: Int, message: ByteArray?) {
        synchronized(lock) { ended = true }
        val failure = if (error == 0) null else failure(GabrielError.of(error), message?.decodeToString().orEmpty())
        head.completeExceptionally(failure ?: GabrielException(GabrielError.Protocol, "The response has no head"))
        chunks.close(failure)
        wanted.close()
    }

    private fun failure(error: GabrielError, message: String): Throwable = when (error) {
        // the core has no limit for the whole transfer here, so this is the connect timeout
        GabrielError.Timeout -> ConnectTimeoutException(request, GabrielException(error, message))
        GabrielError.Cancelled -> CancellationException("The request was cancelled")
        else -> GabrielException(error, message)
    }

    /* ---- the request body ---- */

    /** Writes a chunk each time the core has taken the last one, so about one is in memory. */
    private suspend fun upload(content: OutgoingContent, length: Long?) {
        val source = when (content) {
            is OutgoingContent.ReadChannelContent -> content.readFrom()
            is OutgoingContent.WriteChannelContent -> scope.writer { content.writeTo(channel) }.channel
            else -> return
        }
        var complete = false
        try {
            val buffer = ByteArray(CHUNK)
            var sent = 0L
            for (offset in wanted) {
                // curl sends the request again on a new connection; a stream can be read only once
                if (offset < sent || complete) throw IOException("The connection was lost and a streamed body cannot be sent again")
                val n = source.readAvailable(buffer)
                if (n < 0) {
                    // also how a source that failed ends: without this, half a body would pass for a whole one
                    source.closedCause?.let { throw it }
                    if (length != null && sent != length) throw IOException("The body has $sent bytes, its Content-Length is $length")
                    complete = true
                    if (!client.endBody(task, sent)) break // the response is complete: the rest is not needed
                } else {
                    if (length != null && sent + n > length) throw IOException("The body is longer than its Content-Length, $length")
                    if (!client.writeBody(task, sent, buffer, n)) break
                    sent += n
                }
            }
        } catch (cause: CancellationException) {
            throw cause
        } catch (cause: Throwable) {
            fail(cause)
        } finally {
            if (!complete) source.cancel()
        }
    }

    private fun fail(cause: Throwable) {
        head.completeExceptionally(cause)
        chunks.close(cause)
        cancel()
    }

    /* ---- time and cancelling ---- */

    /**
     * Waits for the response head. Ktor's socket timeout is the time without a byte either way,
     * so an upload that still goes on starts it again.
     */
    private suspend fun awaitHead(): Head {
        val limit = socketTimeout ?: return head.await()
        while (!head.isCompleted) {
            withTimeoutOrNull(limit) {
                select<Unit> {
                    head.onJoin { }
                    ticks.onReceive { }
                }
            } ?: throw SocketTimeoutException(request, null)
        }
        return head.await()
    }

    /** The next piece of the body; the time counts only while the reader waits for one. */
    private suspend fun nextChunk(): ByteArray? {
        val limit = socketTimeout
        val next = if (limit == null) {
            chunks.receiveCatching()
        } else {
            withTimeoutOrNull(limit) { chunks.receiveCatching() } ?: throw SocketTimeoutException(request, null)
        }
        return next.getOrNull() ?: next.exceptionOrNull()?.let { throw it }
    }

    private fun setTask(id: Long) {
        val late = synchronized(lock) {
            task = id
            cancelled && !ended
        }
        if (late) client.cancel(id)
    }

    fun cancel() {
        val id = synchronized(lock) {
            cancelled = true
            if (ended) 0L else task
        }
        if (id != 0L) client.cancel(id)
    }

    private companion object {
        const val HIGH = 256 * 1024
        const val LOW = 64 * 1024
        const val CHUNK = 64 * 1024
    }
}

private fun OutgoingContent.unwrapped(): OutgoingContent =
    if (this is OutgoingContent.ContentWrapper) delegate().unwrapped() else this
