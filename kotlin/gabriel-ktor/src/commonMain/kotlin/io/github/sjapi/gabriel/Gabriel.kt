package io.github.sjapi.gabriel

import io.ktor.client.engine.HttpClientEngine
import io.ktor.client.engine.HttpClientEngineConfig
import io.ktor.client.engine.HttpClientEngineFactory
import kotlinx.io.IOException

/**
 * A Ktor engine on top of Gabriel: libcurl, OpenSSL and its own HTTP/2 and HTTP/3, the same
 * on iOS and Android.
 *
 * ```kotlin
 * val client = HttpClient(Gabriel) {
 *     engine { httpVersion = GabrielHttpVersion.Http3 }
 * }
 * ```
 */
public data object Gabriel : HttpClientEngineFactory<GabrielEngineConfig> {
    override fun create(block: GabrielEngineConfig.() -> Unit): HttpClientEngine =
        GabrielEngine(GabrielEngineConfig().apply(block))

    /** "Gabriel/x.y.z libcurl/x.y.z OpenSSL/x.y.z ..." */
    public val version: String get() = nativeVersion()
}

public enum class GabrielHttpVersion(internal val code: Int) {
    /** HTTP/2 when the server offers it, else HTTP/1.1. */
    Automatic(0),

    /** Always HTTP/1.1. */
    Http1(1),

    /** HTTP/3 (QUIC) for https, raced against HTTP/2 and HTTP/1.1 over TCP. */
    Http3(2),
}

public class GabrielEngineConfig : HttpClientEngineConfig() {
    public var httpVersion: GabrielHttpVersion = GabrielHttpVersion.Automatic

    /** Connections to one host. HTTP/2 and HTTP/3 send parallel requests over one. */
    public var maxConnectionsPerHost: Int = 6

    /** Used when the HttpTimeout plugin sets no connect timeout. */
    public var connectTimeoutMillis: Long = 15_000

    /** Path of a PEM file whose certificates replace the system trust store. */
    public var caFile: String? = null

    /**
     * Public keys the server's certificate must have one of, each "sha256//<base64>"; checked
     * in addition to the trust store. Empty: no pinning.
     */
    public var pinnedPublicKeys: List<String> = emptyList()
}

/** Why a request failed. The numbers are those of gab_error in gabriel.h. */
public enum class GabrielError(internal val code: Int) {
    InvalidArgument(1),
    Cancelled(2),
    Timeout(3),
    Resolve(4),
    Connect(5),

    /** The handshake, the certificate or a pin. */
    Tls(6),
    TooManyRedirects(7),
    Send(8),
    Receive(9),
    Protocol(10),
    Internal(11),
    Handshake(12),
    ;

    internal companion object {
        fun of(code: Int): GabrielError = entries.firstOrNull { it.code == code } ?: Internal
    }
}

public class GabrielException internal constructor(public val error: GabrielError, message: String) :
    IOException(message.ifEmpty { "Gabriel: $error" })
