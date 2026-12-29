/*
 * In-process HTTP/1.1 test server (HTTP or HTTPS) for Gabriel tests, with an
 * optional HTTP/2 mode over TLS. Listens on 127.0.0.1 on a random port. Routes:
 *
 *   /get               200, body "GET /get"
 *   /method            body is the request method
 *   /echo              body is the request body (also a chunked one)
 *   /tls               body is the TLS version of the connection ("TLSv1.3"), "none" without TLS
 *   /echo-trailers     body is the trailer lines of a chunked request body
 *   /headers           body is the request header lines
 *   /headers-out       X-Custom: hello, X-Multi: a, X-Multi: b
 *   /status/<code>     responds with <code>
 *   /early/<code>      <code> (a 3xx to /method) as soon as the request head is read, its body
 *                      "early" 1 s later (none for 204); the request body is read only after that, and dropped
 *   /redirect/<n>      302 to /redirect/<n-1>, finally to /get
 *   /redirect-to?<url> 302 to <url>
 *   /redirect-code/<code>?<url>  <code> (300-399) to <url>, body "moved" (none for 304)
 *   /trailer-location  301 without Location, body "moved", then a trailer "Location: /get"
 *   /trailers          chunked "hello", then the trailers X-One: 1 and X-Two: 2
 *   /trailers-only     an empty chunked body, then the trailer X-One: 1
 *   /redirect-gzip?<url>     302 to <url> with Content-Encoding: gzip and a body that is not gzip
 *   /redirect-endless?<url>  302 to <url> with a body that never ends (HTTP/1.1, until the client closes)
 *   /request           body is the method, the request header lines, a blank line and the body
 *   /bytes/<n>         n bytes, byte i = (i * 31) % 251
 *   /delay/<ms>        waits, then "ok"; /delay/<ms>?<url> waits, then 302 to <url>
 *   /barrier/<n>       waits until n requests are in /barrier at once, then "ok"; 504 after 20 s
 *   /hang              never answers (until the server stops)
 *   /stream/<n>        chunked: n chunks "chunk-<i>\n", 30 ms apart
 *   /gzip              gzip-encoded "hello gzip " x 100
 *   /sse               text/event-stream: a few events cut into chunks at awkward places
 *   /endless/<s>/<ms>  status s with a body that never ends: "data: tick <i>" events
 *                      (text/event-stream) for 200, else 1 KiB of "x"; one chunk every ms
 *   /close             "ok" with Connection: close
 *   /drop              "ok" with keep-alive, then the server closes the connection
 *   /truncate          Content-Length: 100 but only 10 bytes, then close
 *   /garbage           a reply that is not HTTP, then close
 *   /empty             close without any reply
 *   /target?...        body is the request target (path and query)
 *   /auth/<token>      200 with "Authorization: Bearer <token>", otherwise 401
 *   /flaky/<key>/<n>   503 for the first n requests with that key (0-63), then 200 "attempt <i>"
 *   /retry-after/<key>/<s>  first request 429 with Retry-After: <s>, then 200
 *   /seen/<key>/<ms>   counts the request under its key (0-63) at once, waits ms, then "ok"
 *   /json              {"id":42,"full_name":"Anna","created_at":"2026-12-05T10:00:00Z"}
 *   /ws?...            WebSocket echo over HTTP/1.1; options (ping, headers, fragments,
 *                      close=<code>, silent, slow, drop, noread, deaf,
 *                      badaccept, noupgrade, close1byte,
 *                      badutf8, badreason, auth=<token>) are described in test_server.c
 *   /ws-reject         401 instead of a WebSocket handshake
 *
 * HTTP/2-only routes (/h2/rst, /h2/refuse, /h2/goaway, ...) and HTTP/3-only routes
 * (/h3/reset, /h3/close) are listed in test_server.c.
 */
#ifndef GABRIEL_TEST_SERVER_H
#define GABRIEL_TEST_SERVER_H

#include <stdbool.h>
#include <stdint.h>

typedef struct ts_server ts_server;

/* Both NULL: plain HTTP. Otherwise PEM certificate chain and private key. */
ts_server *ts_server_start(const char *cert_file, const char *key_file);
/* Like ts_server_start; with http2 and TLS it also offers "h2" through ALPN and
 * serves the same routes over HTTP/2, the streams of a connection concurrently. */
ts_server *ts_server_start_http2(const char *cert_file, const char *key_file, bool http2);
/* Like ts_server_start_http2 with HTTP/2, plus HTTP/3 over QUIC on the UDP port with
 * the same number, serving the same routes. With blackhole the UDP port drops every
 * packet instead, like a network that blocks QUIC. QUIC listens on 127.0.0.1, so a
 * client that tries "localhost" as ::1 first sees that attempt refused; with ipv6 it
 * listens on ::1 instead, and that first attempt succeeds. TCP is on 127.0.0.1 in
 * both cases. NULL without a certificate, or when the package was built without
 * ngtcp2 and nghttp3. */
ts_server *ts_server_start_http3(const char *cert_file, const char *key_file, bool blackhole, bool ipv6);
/* Closes the UDP socket of an HTTP/3 server ms milliseconds from now, so that later QUIC
 * packets are refused (ICMP port unreachable) instead of answered or dropped. */
void ts_server_h3_refuse_after(ts_server *server, int ms);
/* Waits ms milliseconds before every TLS handshake on TCP: a slow TLS server. */
void ts_server_set_tls_delay(ts_server *server, int ms);
/* With tls12, new TLS connections use TLS 1.2 at most; call before any request. */
void ts_server_set_max_tls(ts_server *server, bool tls12);
/* Whether ts_server_start_http3 can work: the package was built with ngtcp2 and nghttp3. */
bool ts_server_http3_supported(void);
uint16_t ts_server_port(const ts_server *server);
/* QUIC connections accepted so far. */
uint32_t ts_server_h3_connections(const ts_server *server);
/* QUIC connections whose TLS handshake resumed an earlier session. */
uint32_t ts_server_h3_resumed(const ts_server *server);
/* HTTP/3 requests received so far. */
uint32_t ts_server_h3_requests(const ts_server *server);
/* CONNECTION_CLOSE frames sent so far: QUIC connections the server has closed. */
uint32_t ts_server_h3_closed(const ts_server *server);
/* Closes every open QUIC connection at once (CONNECTION_CLOSE, H3_NO_ERROR), like a
 * server that goes away without GOAWAY. */
void ts_server_h3_close_connections(ts_server *server);
/* TCP connections accepted so far. */
uint32_t ts_server_connections(const ts_server *server);
/* TLS connections that resumed an earlier session. */
uint32_t ts_server_resumed_sessions(const ts_server *server);
/* Requests seen so far with this key (0-63) by /flaky, /retry-after and the /h2 routes. */
uint32_t ts_server_hits(const ts_server *server, int key);
/* PING frames received by /ws so far. */
uint32_t ts_server_ws_pings(const ts_server *server);
/* PONG frames received by /ws so far. */
uint32_t ts_server_ws_pongs(const ts_server *server);
/* /ws connections currently open. */
int ts_server_ws_open(const ts_server *server);
/* /endless responses the server is still sending. */
int ts_server_endless_open(const ts_server *server);
/* Status code of the last CLOSE frame /ws received from a client; 0 before any. */
int ts_server_ws_close_code(const ts_server *server);
void ts_server_stop(ts_server *server);

#endif
