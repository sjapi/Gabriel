package io.github.sjapi.gabriel

import io.ktor.client.HttpClient
import io.ktor.client.HttpClientConfig
import io.ktor.client.call.body
import io.ktor.client.network.sockets.SocketTimeoutException
import io.ktor.client.plugins.HttpRequestTimeoutException
import io.ktor.client.plugins.HttpTimeout
import io.ktor.client.plugins.compression.ContentEncoding
import io.ktor.client.plugins.sse.SSE
import io.ktor.client.plugins.sse.sse
import io.ktor.client.plugins.timeout
import io.ktor.client.plugins.websocket.WebSocketException
import io.ktor.client.plugins.websocket.WebSockets
import io.ktor.client.plugins.websocket.webSocket
import io.ktor.client.request.get
import io.ktor.client.request.head
import io.ktor.client.request.header
import io.ktor.client.request.post
import io.ktor.client.request.prepareGet
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsBytes
import io.ktor.client.statement.bodyAsChannel
import io.ktor.client.statement.bodyAsText
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpProtocolVersion
import io.ktor.http.content.OutgoingContent
import io.ktor.utils.io.ByteReadChannel
import io.ktor.utils.io.ByteWriteChannel
import io.ktor.utils.io.readByte
import io.ktor.utils.io.writeFully
import io.ktor.websocket.CloseReason
import io.ktor.websocket.Frame
import io.ktor.websocket.close
import io.ktor.websocket.readBytes
import io.ktor.websocket.readText
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.io.IOException
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds

/** The server of Gabriel's Swift tests (Tests/GabrielTestSupport), in this process. */
internal expect class TestServer(tls: Boolean) {
    val port: Int

    /** /endless responses still being sent. */
    val endless: Int

    /** Code of the last CLOSE frame a client sent. */
    val closeCode: Int
    fun stop()
}

internal expect fun fixture(name: String): String
internal expect fun readFixture(name: String): String

/** GABRIEL_ONLINE=1: also the tests that need the internet. */
internal expect val online: Boolean

private fun pattern(size: Int) = ByteArray(size) { ((it.toLong() * 31) % 251).toByte() }

class EngineTest {
    private fun run(
        tls: Boolean = false,
        version: GabrielHttpVersion = GabrielHttpVersion.Automatic,
        engine: GabrielEngineConfig.() -> Unit = {},
        config: HttpClientConfig<GabrielEngineConfig>.() -> Unit = {},
        block: suspend CoroutineScope.(HttpClient, String, TestServer) -> Unit,
    ) {
        val server = TestServer(tls)
        try {
            val client = HttpClient(Gabriel) {
                engine {
                    httpVersion = version
                    if (tls) caFile = fixture("test-ca.pem")
                    engine()
                }
                config()
            }
            runBlocking {
                withTimeout(30.seconds) {
                    block(client, if (tls) "https://localhost:${server.port}" else "http://127.0.0.1:${server.port}", server)
                }
            }
            client.close()
        } finally {
            server.stop()
        }
    }

    @Test
    fun versionNamesTheLibraries() {
        for (name in listOf("Gabriel/", "libcurl/", "OpenSSL/", "nghttp2/", "ngtcp2/", "nghttp3/")) {
            assertTrue(name in Gabriel.version, Gabriel.version)
        }
    }

    @Test
    fun get() = run { client, url, _ ->
        val response = client.get("$url/get")
        assertEquals(200, response.status.value)
        assertEquals("GET /get", response.bodyAsText())
        assertEquals(HttpProtocolVersion.HTTP_1_1, response.version)
    }

    @Test
    fun http2() = run(tls = true) { client, url, _ ->
        val response = client.get("$url/get")
        assertEquals("GET /get", response.bodyAsText())
        assertEquals(HttpProtocolVersion.HTTP_2_0, response.version)
    }

    @Test
    fun http3() = run(tls = true, version = GabrielHttpVersion.Http3) { client, url, _ ->
        val response = client.get("$url/get")
        assertEquals("GET /get", response.bodyAsText())
        assertEquals("HTTP/3.0", response.version.toString())
    }

    @Test
    fun headersBothWays() = run { client, url, _ ->
        val sent = client.get("$url/headers") { header("X-Text", "héllo") }.bodyAsText()
        assertTrue("X-Text: héllo" in sent, sent)
        val response = client.get("$url/headers-out")
        assertEquals("hello", response.headers["X-Custom"])
        assertEquals(listOf("a", "b"), response.headers.getAll("X-Multi"))
    }

    @Test
    fun aHeaderWithALineBreakIsRefused() = run { client, url, _ ->
        assertFailsWith<Exception> { client.get("$url/get") { header("X-Bad", "a\r\nX-Injected: 1") } }
        assertFailsWith<Exception> { client.get("$url/get") { header("X-Bad", "a\u0000b") } }
        assertEquals("GET /get", client.get("$url/get").bodyAsText())
    }

    @Test
    fun postBytes() = run { client, url, _ ->
        val body = pattern(300_000)
        assertContentEquals(body, client.post("$url/echo") { setBody(body) }.bodyAsBytes())
        assertEquals("", client.post("$url/echo").bodyAsText())
    }

    private class Streamed(val bytes: ByteArray, override val contentLength: Long?) : OutgoingContent.WriteChannelContent() {
        override suspend fun writeTo(channel: ByteWriteChannel) {
            for (start in bytes.indices step 10_000) channel.writeFully(bytes, start, minOf(start + 10_000, bytes.size))
        }
    }

    @Test
    fun streamedBodies() {
        val body = pattern(1_000_000)
        for (version in listOf(GabrielHttpVersion.Http1, GabrielHttpVersion.Automatic, GabrielHttpVersion.Http3)) {
            run(tls = true, version = version) { client, url, _ ->
                for (length in listOf(null, body.size.toLong())) {
                    val answer = client.post("$url/echo") { setBody(Streamed(body, length)) }.bodyAsBytes()
                    assertContentEquals(body, answer, "$version, length $length")
                }
                val read = client.post("$url/echo") { setBody(ByteReadChannel(body)) }.bodyAsBytes()
                assertContentEquals(body, read, "$version, ByteReadChannel")
            }
        }
    }

    @Test
    fun aStreamedBodyOfTheWrongLengthFails() = run { client, url, _ ->
        for (length in listOf(50_000L, 200_000L)) {
            assertFailsWith<IOException>("length $length") {
                client.post("$url/echo") { setBody(Streamed(pattern(100_000), length)) }.bodyAsBytes()
            }
        }
    }

    @Test
    fun anErrorOfTheBodyReachesTheCaller() = run { client, url, _ ->
        val failing = object : OutgoingContent.WriteChannelContent() {
            override suspend fun writeTo(channel: ByteWriteChannel) {
                channel.writeFully(ByteArray(1000))
                throw IllegalStateException("no more")
            }
        }
        val error = assertFailsWith<Throwable> { client.post("$url/echo") { setBody(failing) }.bodyAsText() }
        assertTrue(generateSequence(error) { it.cause }.any { "no more" in it.message.orEmpty() }, error.toString())
        assertEquals("GET /get", client.get("$url/get").bodyAsText())
    }

    @Test
    fun largeDownload() {
        for (version in listOf(GabrielHttpVersion.Automatic, GabrielHttpVersion.Http3)) {
            run(tls = true, version = version) { client, url, _ ->
                assertContentEquals(pattern(8_000_000), client.get("$url/bytes/8000000").bodyAsBytes())
            }
        }
    }

    @Test
    fun aSlowReaderGetsEveryByte() = run(tls = true) { client, url, _ ->
        client.prepareGet("$url/bytes/2000000").execute { response ->
            val channel = response.bodyAsChannel()
            val expected = pattern(2_000_000)
            for (i in expected.indices) {
                if (i % 200_000 == 0) delay(20.milliseconds)
                if (channel.readByte() != expected[i]) error("byte $i differs")
            }
            assertTrue(channel.isClosedForRead || !channel.awaitContent())
        }
    }

    @Test
    fun parallelRequests() = run(tls = true) { client, url, _ ->
        val bodies = (0 until 200).map { i -> async { client.get("$url/target?$i").bodyAsText() } }.awaitAll()
        assertEquals((0 until 200).map { "/target?$it" }, bodies)
    }

    @Test
    fun gzipIsDecodedOnce() {
        val expected = "hello gzip ".repeat(100)
        run { client, url, _ ->
            val response = client.get("$url/gzip")
            assertEquals(expected, response.bodyAsText())
            assertNull(response.headers[HttpHeaders.ContentEncoding])
        }
        run(config = { install(ContentEncoding) { gzip() } }) { client, url, _ ->
            assertEquals(expected, client.get("$url/gzip").bodyAsText())
        }
    }

    @Test
    fun headHasNoBody() = run { client, url, _ ->
        val response = client.head("$url/bytes/1000")
        assertEquals("1000", response.headers[HttpHeaders.ContentLength])
        assertEquals(0, response.bodyAsBytes().size)
        assertEquals(204, client.get("$url/status/204").status.value)
    }

    @Test
    fun ktorFollowsRedirects() = run { client, url, _ ->
        assertEquals("GET /get", client.get("$url/redirect/3").bodyAsText())
    }

    @Test
    fun errors() = run { client, url, _ ->
        assertEquals(GabrielError.Connect, assertFailsWith<GabrielException> { client.get("http://127.0.0.1:1/") }.error)
        assertEquals(GabrielError.Receive, assertFailsWith<GabrielException> { client.get("$url/empty") }.error)
        assertFailsWith<Exception> { client.get("$url/truncate").bodyAsText() }
    }

    @Test
    fun anUntrustedCertificateIsRefused() = run(tls = true, engine = { caFile = null }) { client, url, _ ->
        assertEquals(GabrielError.Tls, assertFailsWith<GabrielException> { client.get("$url/get") }.error)
    }

    /** The system's own trust store, which no local server can show. */
    @Test
    fun realServers() {
        if (!online) return
        for (version in GabrielHttpVersion.entries) {
            run(version = version) { client, _, _ ->
                val response = client.get("https://www.cloudflare.com/cdn-cgi/trace")
                assertEquals(200, response.status.value)
                println("$version: ${response.version}")
                assertEquals(
                    GabrielError.Tls,
                    assertFailsWith<GabrielException> { client.get("https://self-signed.badssl.com/") }.error,
                )
            }
        }
    }

    @Test
    fun pins() {
        val right = readFixture("server-pin.txt").trim()
        run(tls = true, engine = { pinnedPublicKeys = listOf(right) }) { client, url, _ ->
            assertEquals("GET /get", client.get("$url/get").bodyAsText())
        }
        val wrong = "sha256//AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
        run(tls = true, engine = { pinnedPublicKeys = listOf(wrong) }) { client, url, _ ->
            assertEquals(GabrielError.Tls, assertFailsWith<GabrielException> { client.get("$url/get") }.error)
        }
    }

    @Test
    fun timeouts() = run(config = { install(HttpTimeout) }) { client, url, _ ->
        assertFailsWith<HttpRequestTimeoutException> { client.get("$url/hang") { timeout { requestTimeoutMillis = 200 } } }
        assertFailsWith<SocketTimeoutException> { client.get("$url/hang") { timeout { socketTimeoutMillis = 200 } } }
        // a chunk every 30 ms: slower in all than the limit, never silent for that long
        val text = client.get("$url/stream/20") { timeout { socketTimeoutMillis = 400 } }.bodyAsText()
        assertEquals(20, text.trim().lines().size)
    }

    @Test
    fun aCancelledRequestEndsItsTransfer() = run { client, url, server ->
        val job = launch {
            client.prepareGet("$url/endless/200/5").execute { response ->
                val channel = response.bodyAsChannel()
                while (true) channel.readByte()
            }
        }
        withTimeout(5.seconds) { while (server.endless == 0) delay(10.milliseconds) }
        job.cancel()
        withTimeout(5.seconds) { while (server.endless != 0) delay(10.milliseconds) }
        assertEquals("GET /get", client.get("$url/get").bodyAsText())
    }

    @Test
    fun aResponseLeftEarlyEndsItsTransfer() = run { client, url, server ->
        client.prepareGet("$url/endless/200/5").execute { it.bodyAsChannel().readByte() }
        withTimeout(5.seconds) { while (server.endless != 0) delay(10.milliseconds) }
    }

    @Test
    fun aClosedClientRefusesRequests() {
        val client = HttpClient(Gabriel)
        client.close()
        assertFailsWith<Exception> { runBlocking { client.get("http://127.0.0.1:1/") } }
    }

    @Test
    fun serverSentEvents() = run(config = { install(SSE) }) { client, url, _ ->
        var events = 0
        client.sse("$url/endless/200/5") { events = incoming.take(5).toList().size }
        assertEquals(5, events)
    }

    @Test
    fun webSocketEcho() {
        for (tls in listOf(false, true)) {
            run(tls = tls, config = { install(WebSockets) }) { client, url, server ->
                client.webSocket("${url.replaceFirst("http", "ws")}/ws") {
                    send(Frame.Text("héllo"))
                    assertEquals("héllo", (incoming.receive() as Frame.Text).readText())
                    val big = pattern(200_000)
                    send(Frame.Binary(true, big))
                    assertContentEquals(big, (incoming.receive() as Frame.Binary).readBytes())
                    send(Frame.Text(""))
                    assertEquals("", (incoming.receive() as Frame.Text).readText())
                    close(CloseReason(4001, "bye"))
                }
                withTimeout(5.seconds) { while (server.closeCode != 4001) delay(10.milliseconds) }
            }
        }
    }

    @Test
    fun webSocketClosedByTheServer() = run(config = { install(WebSockets) }) { client, url, _ ->
        client.webSocket("${url.replaceFirst("http", "ws")}/ws?close=4002") {
            assertTrue(incoming.receiveCatching().isClosed)
            assertEquals(4002, closeReason.await()?.code?.toInt())
        }
    }

    @Test
    fun aRefusedWebSocketHandshakeNamesTheStatus() = run(config = { install(WebSockets) }) { client, url, _ ->
        val error = assertFailsWith<WebSocketException> { client.webSocket("${url.replaceFirst("http", "ws")}/ws-reject") {} }
        assertTrue("401" in error.message.orEmpty(), error.message)
    }

    @Test
    fun resetConnectionsFailsWhatRuns() = run { client, url, _ ->
        val running = async { runCatching { client.get("$url/hang") } }
        delay(200.milliseconds)
        (client.engine as GabrielEngine).resetConnections()
        assertEquals(GabrielError.Receive, (running.await().exceptionOrNull() as? GabrielException)?.error)
        assertEquals("GET /get", client.get("$url/get").body<String>())
    }
}
