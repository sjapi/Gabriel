/*
 * Gabriel — a small HTTP client in C on top of libcurl and OpenSSL.
 *
 * A client owns one network thread that drives every transfer with the
 * libcurl multi interface. Requests can be started and cancelled from any
 * thread. Callbacks of all requests run on that network thread, one at a
 * time, in this order for each request:
 *
 *     on_response (once, at most)  ->  on_data (zero or more)  ->  on_complete (exactly once)
 *
 * with on_trailers, when set and the response has trailers, just before on_complete.
 *
 * WebSockets (gab_ws_open) run on the same thread; see the WebSockets section.
 * HTTP/3 (QUIC) is used only when asked for with GAB_HTTP_3.
 *
 * Do not call gab_client_destroy from inside a callback.
 *
 * TLS: by default certificates are verified against the operating system's
 * trust store (Apple SecTrust on iOS and macOS). Setting gab_config.ca_file
 * replaces the system store with that PEM bundle.
 *
 * Comments starting with two stars are documentation: the reference is
 * generated from them (scripts/docs.sh).
 */
#ifndef GABRIEL_H
#define GABRIEL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/** A client: one network thread and its connections. Create with gab_client_create. */
typedef struct gab_client gab_client;

/** Identifies a started request; 0 is never a valid task. */
typedef uint64_t gab_task;

/** Outcome of a request, passed to on_complete. */
typedef enum gab_error {
    GAB_OK = 0,                     /**< finished; the status may still be an HTTP error */
    GAB_ERR_INVALID_ARGUMENT = 1,   /**< bad client, request or URL */
    GAB_ERR_CANCELLED = 2,          /**< cancelled by gab_client_cancel or gab_client_destroy */
    GAB_ERR_TIMEOUT = 3,            /**< connect or transfer timeout */
    GAB_ERR_RESOLVE = 4,            /**< host name could not be resolved */
    GAB_ERR_CONNECT = 5,            /**< connection refused or unreachable */
    GAB_ERR_TLS = 6,                /**< handshake, certificate or pin failure */
    GAB_ERR_TOO_MANY_REDIRECTS = 7, /**< more redirects than max_redirects */
    GAB_ERR_SEND = 8,               /**< sending the request failed */
    GAB_ERR_RECEIVE = 9,            /**< receiving the response failed */
    GAB_ERR_PROTOCOL = 10,          /**< malformed or unsupported response */
    GAB_ERR_INTERNAL = 11,          /**< anything else */
    GAB_ERR_HANDSHAKE = 12,         /**< WebSocket handshake refused or invalid; on_close's code is the HTTP status */
} gab_error;

/** One HTTP header line. */
typedef struct gab_header {
    const char *name;               /**< header name, case-insensitive; an HTTP token (letters, digits, !#$%&'*+-.^_`|~) */
    const char *value;              /**< header value: no control character but HTAB; "" or only
                                         spaces and tabs sends the header empty, except for Host,
                                         Content-Length and Transfer-Encoding, which refuse it */
} gab_header;

/* ---- client ------------------------------------------------------------- */

/** Which HTTP version a client asks for. */
typedef enum gab_http_version {
    GAB_HTTP_AUTOMATIC = 0,         /**< HTTP/2 over TLS when the server offers it (ALPN), else HTTP/1.1; http:// uses HTTP/1.1 */
    GAB_HTTP_1_1 = 1,               /**< always HTTP/1.1, also over TLS */
    GAB_HTTP_3 = 2,                 /**< HTTP/3 over QUIC (UDP) for https://, raced against GAB_HTTP_AUTOMATIC
                                         over TCP: TCP starts when QUIC fails or has no answer within 100 ms,
                                         and the first to connect wins; a certificate or pin that is not
                                         trusted ends the request at once with GAB_ERR_TLS; http:// uses HTTP/1.1.
                                         Built without ngtcp2 and nghttp3 (gab_version names neither),
                                         this is GAB_HTTP_AUTOMATIC */
} gab_http_version;

/** Client settings. Start from gab_config_default(). */
typedef struct gab_config {
    const char *user_agent;          /**< NULL: "Gabriel/<version>"; a control character but HTAB fails gab_client_create */
    const char *ca_file;             /**< PEM bundle replacing the system trust store, or NULL */
    const char *pinned_public_key;   /**< "sha256//<base64>[;sha256//...]" or NULL */
    double connect_timeout;          /**< seconds; 0: 15 */
    uint32_t max_connections_per_host; /**< 0: 6; HTTP/2 and HTTP/3 send parallel requests over one connection; WebSockets do not count */
    gab_http_version http_version;   /**< 0: GAB_HTTP_AUTOMATIC */
    double ws_ping_interval;         /**< seconds between WebSocket PINGs; a socket fails with GAB_ERR_TIMEOUT
                                          when no PONG arrives before the next one is due. 0: no PINGs */
} gab_config;

/** Default settings: system trust store, 15 s connect timeout, 6 connections per host,
 *  HTTP/2 when the server offers it. */
gab_config gab_config_default(void);

/** Creates a client and starts its network thread. NULL config uses the
 *  defaults. Strings in the config are copied. Returns NULL on failure, also when
 *  user_agent holds a control character other than HTAB. */
gab_client *gab_client_create(const gab_config *config);

/** Cancels unfinished requests (their on_complete runs with GAB_ERR_CANCELLED
 *  before this returns), stops the network thread and frees the client. */
void gab_client_destroy(gab_client *client);

/* ---- requests ----------------------------------------------------------- */

/** A TLS protocol version, the lowest or highest a request may use. */
typedef enum gab_tls_version {
    GAB_TLS_DEFAULT = 0, /**< lowest: TLS 1.2; highest: the highest the TLS library supports (1.3) */
    GAB_TLS_1_2,         /**< TLS 1.2 */
    GAB_TLS_1_3,         /**< TLS 1.3 */
} gab_tls_version;

/** A request. Start from gab_request_make(); everything is copied on start. */
typedef struct gab_request {
    const char *method;              /**< "GET", "POST", ...; NULL: "GET" */
    const char *url;                 /**< http:// or https:// */
    const gab_header *headers;       /**< request headers, or NULL */
    size_t header_count;             /**< number of headers */
    const void *body;                /**< request body or NULL; copied when the request starts */
    size_t body_length;              /**< body size in bytes */
    double timeout;                  /**< whole transfer, seconds; 0: no limit */
    uint32_t max_redirects;          /**< 0: redirects are returned, not followed. Followed are 301, 302,
                                          303, 307 and 308; others, 300 and 304 too, are returned.
                                          After a redirect to another origin (scheme, host or port; so
                                          also http to https on the same host), of the request's headers
                                          only Accept, Accept-Language, Content-Language, Range, If-Range,
                                          If-None-Match, If-Modified-Since, If-Match, If-Unmodified-Since,
                                          Last-Event-ID, Cache-Control and, while a body is sent,
                                          Content-Type and Content-Encoding are sent, also on every later
                                          redirect, even back to the first origin; the config's
                                          user_agent is still sent. 301 and 302 turn POST into GET, and
                                          303 every method but GET and HEAD, without the body and its
                                          Content-* headers; other redirects send the method and the body
                                          again, also to another origin. A request to an https URL never
                                          follows one to http: it fails with GAB_ERR_PROTOCOL */
    const char *body_file;           /**< path of a regular file to send as the body in place of body, or
                                          NULL. It must be local, not a placeholder of a file in the cloud
                                          (iCloud Drive), because it is read on the client's network thread.
                                          It is opened when the request starts (gab_client_start returns 0
                                          when it cannot be, when it is such a placeholder, when body is set
                                          too, or for HEAD), and read
                                          in pieces while it is sent, so it is never held in memory. Its
                                          size is taken then: the file must not change while it is sent;
                                          a read that fails, or a file that got shorter, fails the request
                                          with GAB_ERR_INTERNAL.
                                          Sent again from its start after a redirect that keeps the body.
                                          gab_ws_open refuses it */
    bool body_stream;                /**< the body is written while the request runs, with gab_client_write_body
                                          and gab_client_end_body, in place of body and body_file (both NULL;
                                          refused with HEAD, and without on_body_wanted). body_length is its
                                          length, sent as Content-Length, or 0 when it is not known: then
                                          HTTP/1.1 sends it chunked, and only then can trailers follow it.
                                          gab_client_start refuses a Transfer-Encoding header with it, and a
                                          Content-Length header that is not body_length.
                                          No Expect: 100-continue is sent for it, so a body that depends on
                                          the response (a bidirectional stream) works. A redirect that keeps
                                          the body, or a request sent again on a new connection, asks for it
                                          again (on_body_wanted); one that turns the request into GET drops it.
                                          A body sent again must have the same bytes each time.
                                          A response that is complete before the body is ends the request with
                                          GAB_OK, and the rest of the body is not sent, also when it is being
                                          written: GAB_OK does not say that the server got all of it (with a
                                          known length, bytes_sent below body_length shows it did not). Over
                                          HTTP/1.1 such a response is not checked for a gzip or deflate body
                                          that ends too soon. The exception is a
                                          chunked 2xx response over HTTP/1.1: the request then ends only once
                                          the body has, or with its timeout */
    gab_tls_version tls_min;         /**< the lowest TLS version an https:// request may use */
    gab_tls_version tls_max;         /**< the highest; GAB_TLS_1_2 keeps a GAB_HTTP_3 client on TCP (QUIC is
                                          TLS 1.3 only). gab_client_start refuses tls_min above tls_max;
                                          gab_ws_open ignores both */
} gab_request;

/** A request with no body, a 60 s timeout and up to 10 redirects. */
gab_request gab_request_make(const char *method, const char *url);

/** Response head, passed to on_response. Pointers are valid only during the call. */
typedef struct gab_response {
    int status;                      /**< final status after redirects */
    int http_version;                /**< 10, 11, 20 or 30 */
    const char *url;                 /**< effective URL after redirects */
    const gab_header *headers;       /**< of the final response, in order received */
    size_t header_count;             /**< number of headers */
} gab_response;

/** Timing and sizes of a transfer. Times are seconds since the start. */
typedef struct gab_metrics {
    double name_lookup;              /**< DNS resolution done */
    double connect;                  /**< TCP connection established (HTTP/3: QUIC handshake done) */
    double tls_handshake;            /**< TLS handshake done (part of the QUIC handshake for HTTP/3); 0 for plain HTTP */
    double first_byte;               /**< first response byte received */
    double total;                    /**< whole transfer finished */
    uint64_t bytes_sent;             /**< request body bytes; for a chunked body_stream with the chunk framing */
    uint64_t bytes_received;         /**< response body bytes, after decoding */
    uint32_t redirects;              /**< redirects followed */
    bool reused_connection;          /**< an open connection was reused */
} gab_metrics;

/** Callbacks of one request. They run on the network thread, one at a time. */
typedef struct gab_callbacks {
    void *context;                   /**< passed to every callback */
    /** Final response head; pointers are valid only during the call. */
    void (*on_response)(void *context, const gab_response *response);
    /** A piece of the decoded body. */
    void (*on_data)(void *context, const void *data, size_t length);
    /** Always called exactly once, last. message is a readable detail or "". */
    void (*on_complete)(void *context, gab_error error, const char *message, const gab_metrics *metrics);
    /** Optional, NULL: none. Body bytes sent so far, of total (0 for a body_stream of unknown
     *  length, whose bytes include the chunk framing over HTTP/1.1), each time more are sent;
     *  sent reaches total only once the whole body is sent, so not when the server answers
     *  (413, a redirect that drops the body) before. A redirect that sends the body again, or a
     *  request sent again on a new connection (HTTP/2 REFUSED_STREAM, say), starts again from 0. */
    void (*on_upload_progress)(void *context, uint64_t sent, uint64_t total);
    /** Optional, NULL: none. The trailer fields that followed the body (HTTP/1.1 chunked,
     *  HTTP/2, HTTP/3), in order received; called only when there are some, after the last
     *  on_data and just before on_complete with GAB_OK. Pointers are valid only during the
     *  call. Without it, trailers are dropped. */
    void (*on_trailers)(void *context, const gab_header *trailers, size_t count);
    /** Needed with body_stream, NULL otherwise. Curl has taken every body byte written so far
     *  and can take more, or asks for bytes and none are written: write the body from offset,
     *  with gab_client_write_body (or end it). One write at a time, each followed by this call,
     *  keeps the bytes held in memory to about one write (backpressure). Called twice in a row
     *  for the same offset only when the body must be sent again. An offset below the bytes
     *  already written, or any call after the body was ended (even an empty body, ended at 0),
     *  means the body must be sent again from 0: after a redirect that keeps it, or when curl
     *  sends the request again on a new connection. The first call can come before gab_client_start
     *  returns: write to the task passed here, not to the one gab_client_start returns. */
    void (*on_body_wanted)(void *context, gab_task task, uint64_t offset);
} gab_callbacks;

/** Starts a request. Returns 0 without calling any callback when the client,
 *  request or URL is invalid, the method or a header name is not an HTTP token,
 *  a header value holds a control character other than HTAB, or Host,
 *  Content-Length or Transfer-Encoding is blank. Request data is copied before
 *  returning. */
gab_task gab_client_start(gab_client *client, const gab_request *request, const gab_callbacks *callbacks);

/** Writes bytes of the body of a body_stream request; offset is where they start in the body.
 *  Bytes before the offset curl needs next are skipped, so a body written again from 0 after
 *  on_body_wanted asked for a smaller offset is fine. Its bytes must be the same each time: a
 *  write of the old attempt that races with the rewind can be taken into the new one, and the
 *  bytes it covered are then skipped when written again. Data is copied before returning; curl takes
 *  it later, and on_body_wanted follows. Thread-safe. Returns false when the task is unknown,
 *  finished or not a body_stream request, when its body has ended, when offset is past the
 *  bytes written so far, or when the body would grow beyond body_length. After a redirect that
 *  turned the request into GET, returns true and drops the bytes. */
bool gab_client_write_body(gab_client *client, gab_task task, uint64_t offset, const void *data, size_t length);

/** Ends the body of a body_stream request at offset, its whole length, followed by the trailer
 *  fields (count 0: none). Trailers need a body of unknown length (body_length 0), which only
 *  HTTP/1.1 sends chunked: when curl read the end of the body over HTTP/2 or HTTP/3, the request
 *  fails with GAB_ERR_SEND once its response is complete. When it did not (a response that came
 *  first, a redirect that turned the request into GET), the trailers are dropped without an
 *  error: after a 303, say, this returns true. Thread-safe. Returns false as
 *  gab_client_write_body does, when offset is not the length written (or not body_length), or
 *  when a trailer is invalid as a header is (gab_client_start) or comes with a known length. */
bool gab_client_end_body(gab_client *client, gab_task task, uint64_t offset, const gab_header *trailers,
                         size_t trailer_count);

/** Cancels a running request; its on_complete follows with GAB_ERR_CANCELLED.
 *  Returns false when the task is unknown or already finished. */
bool gab_client_cancel(gab_client *client, gab_task task);

/** Pauses (paused true) or resumes the response body of a running request: backpressure
 *  for a reader slower than the network. While paused, on_data is not called and curl stops
 *  reading the response; over HTTP/2 and HTTP/3 only this request's stream waits, not the
 *  connection. The request's timeout keeps running. Thread-safe; returns false when the task is
 *  unknown, already finished or a WebSocket. */
bool gab_client_pause_response(gab_client *client, gab_task task, bool paused);

/** Call when the network the client's connections use is gone, as when an iPhone leaves
 *  Wi-Fi for cellular: such a connection often says nothing, so a request on it would
 *  wait for its whole timeout. Every running request fails with GAB_ERR_RECEIVE and the
 *  message "the network changed", every WebSocket closes with GAB_ERR_RECEIVE and code
 *  1006, and every connection is closed. The TLS session cache is dropped too, so the
 *  next connection to each server does a full handshake. Requests started later open new connections;
 *  one started at about the same moment may still fail with the others. Thread-safe;
 *  returns at once, the callbacks follow on the network thread. */
void gab_client_reset_connections(gab_client *client);

/* ---- WebSockets --------------------------------------------------------- */

/*
 * A WebSocket (RFC 6455) is one more transfer on the client's network thread.
 * Its callbacks run there, one at a time, in this order:
 *
 *     on_open (once, at most)  ->  on_message (zero or more)  ->  on_close (exactly once)
 *
 * PINGs from the server are answered automatically. Messages are sent in
 * frames of 64 KiB, so control frames are not held up by large messages. A
 * message larger than 16 MiB closes the socket with code 1009 and
 * GAB_ERR_PROTOCOL; text that is not UTF-8 with 1007. A dead connection is
 * noticed only through ws_ping_interval. Sending has no backpressure. WebSockets
 * always use HTTP/1.1, also over TLS, and each has a connection of its own for
 * its whole life; sockets do not count toward max_connections_per_host. There is no compression
 * (permessage-deflate) and no reconnect: open a new socket instead.
 */

/** Type of a WebSocket message. */
typedef enum gab_ws_type {
    GAB_WS_TEXT = 1,                 /**< UTF-8 text */
    GAB_WS_BINARY = 2,               /**< bytes */
} gab_ws_type;

/** Callbacks of one WebSocket. They run on the network thread, one at a time. */
typedef struct gab_ws_callbacks {
    void *context;                   /**< passed to every callback */
    /** The handshake succeeded (status 101); pointers are valid only during the call. */
    void (*on_open)(void *context, const gab_response *response);
    /** One whole message, its fragments joined; data is valid only during the call. */
    void (*on_message)(void *context, gab_ws_type type, const void *data, size_t length);
    /** Always called exactly once, last. GAB_OK after a close handshake: code and reason
     *  are the server's (1005 when it sent no code), or ours when the server closed the
     *  connection without answering our CLOSE. Otherwise the socket failed and reason is
     *  a readable detail; code is 1006, or with GAB_ERR_PROTOCOL the code we closed with
     *  (1002 bad close frame, 1007 text not UTF-8, 1009 message too big), or with
     *  GAB_ERR_HANDSHAKE the HTTP status (101 when the 101 answer was invalid). */
    void (*on_close)(void *context, gab_error error, int code, const char *reason);
} gab_ws_callbacks;

/** Opens a WebSocket. The URL is ws://, wss://, http:// or https:// (the last two
 *  are sent as ws:// and wss://). Headers are sent with the handshake; method,
 *  body and max_redirects are ignored. The request timeout covers only the
 *  handshake; an open socket has no time limit (see ws_ping_interval).
 *  Returns 0 without calling any callback when the client, request, URL or a
 *  header is invalid (as for gab_client_start). Close with gab_ws_close, or abort
 *  at once with gab_client_cancel. */
gab_task gab_ws_open(gab_client *client, const gab_request *request, const gab_ws_callbacks *callbacks);

/** Queues a message; messages are sent in the order queued, also before the socket
 *  is open. Data is copied before returning. Thread safe. Returns false when the
 *  socket is unknown, closing or finished, or the type is invalid. */
bool gab_ws_send(gab_client *client, gab_task ws, gab_ws_type type, const void *data, size_t length);

/** Starts the close handshake after the messages already queued: sends a CLOSE
 *  frame with code (0: 1000) and reason (NULL: none, cut to 123 bytes), then
 *  waits up to 2 s for the server's CLOSE before finishing with on_close. Thread
 *  safe. Returns false when the socket is unknown, already closing or finished, or
 *  the code is not one a client may send (1000-1003, 1007-1014, 3000-4999). */
bool gab_ws_close(gab_client *client, gab_task ws, int code, const char *reason);

/* ---- misc --------------------------------------------------------------- */

/** Short name of an error, such as "timeout". */
const char *gab_error_name(gab_error error);

/** "Gabriel/0.4.0 libcurl/x.y.z OpenSSL/x.y.z ... nghttp2/x.y.z ngtcp2/x.y.z nghttp3/x.y.z" */
const char *gab_version(void);

#ifdef __cplusplus
}
#endif

#endif /* GABRIEL_H */
