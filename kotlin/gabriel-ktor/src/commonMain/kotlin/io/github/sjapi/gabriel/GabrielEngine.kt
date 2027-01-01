@file:OptIn(InternalAPI::class, InternalCoroutinesApi::class, DelicateCoroutinesApi::class)

package io.github.sjapi.gabriel

import io.ktor.client.engine.HttpClientEngineBase
import io.ktor.client.engine.HttpClientEngineCapability
import io.ktor.client.engine.callContext
import io.ktor.client.engine.mergeHeaders
import io.ktor.client.plugins.HttpTimeoutCapability
import io.ktor.client.plugins.HttpTimeoutConfig
import io.ktor.client.plugins.sse.SSECapability
import io.ktor.client.plugins.websocket.WEBSOCKETS_KEY
import io.ktor.client.plugins.websocket.WebSocketCapability
import io.ktor.client.request.HttpRequestData
import io.ktor.client.request.HttpResponseData
import io.ktor.client.request.ResponseAdapterAttributeKey
import io.ktor.client.request.isUpgradeRequest
import io.ktor.http.Headers
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpProtocolVersion
import io.ktor.http.HttpStatusCode
import io.ktor.http.headers
import io.ktor.util.date.GMTDate
import io.ktor.utils.io.InternalAPI
import io.ktor.utils.io.locks.SynchronizedObject
import io.ktor.utils.io.locks.synchronized
import kotlinx.coroutines.CompletableJob
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.DelicateCoroutinesApi
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.InternalCoroutinesApi
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlin.coroutines.CoroutineContext

public class GabrielEngine internal constructor(override val config: GabrielEngineConfig) :
    HttpClientEngineBase("gabriel") {

    override val supportedCapabilities: Set<HttpClientEngineCapability<*>> =
        setOf(HttpTimeoutCapability, WebSocketCapability, SSECapability)

    private val requests: CompletableJob = SupervisorJob(super.coroutineContext.job)
    override val coroutineContext: CoroutineContext = super.coroutineContext + requests

    /** In the C API the connect timeout and the ping interval belong to a client, in Ktor to a request. */
    private data class Key(val connectTimeoutMillis: Long, val pingMillis: Long)

    private val lock = SynchronizedObject()
    private val clients = HashMap<Key, NativeClient>()

    init {
        GlobalScope.launch(super.coroutineContext, start = CoroutineStart.ATOMIC) {
            withContext(NonCancellable) {
                requests.join()
                synchronized(lock) { clients.values.toList() }.forEach { it.destroy() }
            }
        }
    }

    override fun close() {
        super.close()
        requests.complete()
    }

    /**
     * Call when the device moves to another network, as from Wi-Fi to cellular: connections of the
     * old one often say nothing, and a request on them would wait for its whole timeout. Running
     * requests fail with [GabrielError.Receive]; later ones open new connections.
     */
    public fun resetConnections() {
        synchronized(lock) { clients.values.toList() }.forEach { it.resetConnections() }
    }

    override suspend fun execute(data: HttpRequestData): HttpResponseData {
        val context = callContext()
        val started = GMTDate()
        val timeout = data.getCapabilityOrNull(HttpTimeoutCapability)
        if (data.isUpgradeRequest()) {
            val plugin = data.attributes[WEBSOCKETS_KEY]
            val session = GabrielWebSocketSession(client(timeout, plugin.pingIntervalMillis), data, context, plugin)
            val head = session.open()
            return HttpResponseData(head.status, started, head.headers, head.version, session, context)
        }
        val transfer = Transfer(client(timeout, 0), data, context, timeout)
        val head = transfer.start()
        val body = transfer.body()
        val adapted = data.attributes.getOrNull(ResponseAdapterAttributeKey)
            ?.adapt(data, head.status, head.headers, body, data.body, context)
        return HttpResponseData(head.status, started, head.headers, head.version, adapted ?: body, context)
    }

    private fun client(timeout: HttpTimeoutConfig?, pingMillis: Long): NativeClient {
        val connect = timeout?.connectTimeoutMillis ?: config.connectTimeoutMillis
        val key = Key(connect, pingMillis.coerceAtLeast(0))
        return synchronized(lock) {
            clients.getOrPut(key) {
                NativeClient(
                    NativeSettings(
                        caFile = config.caFile ?: systemCaFile(),
                        pins = config.pinnedPublicKeys.takeIf { it.isNotEmpty() }?.joinToString(";"),
                        // no limit in Ktor; 0 would be the C default of 15 s
                        connectTimeout = if (connect == HttpTimeoutConfig.INFINITE_TIMEOUT_MS) 1e6 else connect / 1000.0,
                        maxConnectionsPerHost = config.maxConnectionsPerHost,
                        httpVersion = config.httpVersion.code,
                        pingInterval = key.pingMillis / 1000.0,
                    ),
                )
            }
        }
    }
}

internal class Head(status: Int, version: Int, fields: ByteArray, decoded: Boolean) {
    val status: HttpStatusCode = HttpStatusCode.fromValue(status)
    val version: HttpProtocolVersion = when (version) {
        10 -> HttpProtocolVersion.HTTP_1_0
        20 -> HttpProtocolVersion.HTTP_2_0
        30 -> HttpProtocolVersion("HTTP", 3, 0)
        else -> HttpProtocolVersion.HTTP_1_1
    }
    val headers: Headers = decodeFields(fields).let { all ->
        // The core has already decoded the body: these two describe the bytes before that, and
        // Ktor's ContentEncoding plugin would decode it again.
        val drop = decoded && all.any { it.first.equals(HttpHeaders.ContentEncoding, ignoreCase = true) }
        headers {
            for ((name, value) in all) {
                val describesEncoded = name.equals(HttpHeaders.ContentEncoding, ignoreCase = true) ||
                    name.equals(HttpHeaders.ContentLength, ignoreCase = true)
                if (!(drop && describesEncoded)) append(name, value)
            }
        }
    }
}

/** The request's headers but for those in [without], which the core writes itself. */
internal fun HttpRequestData.headerFields(without: Set<String>): ByteArray {
    val fields = ArrayList<String>()
    mergeHeaders(headers, body) { name, value ->
        if (without.none { it.equals(name, ignoreCase = true) }) {
            fields += name
            fields += value
        }
    }
    return encodeFields(fields)
}
