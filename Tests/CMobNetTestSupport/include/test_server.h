/*
 * In-process HTTP/1.1 test server (HTTP or HTTPS) for CMobNet tests.
 * Listens on 127.0.0.1 on a random port. Routes:
 *
 *   /get               200, body "GET /get"
 *   /method            body is the request method
 *   /echo              body is the request body
 *   /headers           body is the request header lines
 *   /headers-out       X-Custom: hello, X-Multi: a, X-Multi: b
 *   /status/<code>     responds with <code>
 *   /redirect/<n>      302 to /redirect/<n-1>, finally to /get
 *   /bytes/<n>         n bytes, byte i = (i * 31) % 251
 *   /delay/<ms>        waits, then "ok"
 *   /stream/<n>        chunked: n chunks "chunk-<i>\n", 30 ms apart
 *   /gzip              gzip-encoded "hello gzip " x 100
 *   /close             "ok" with Connection: close
 */
#ifndef CMOBNET_TEST_SERVER_H
#define CMOBNET_TEST_SERVER_H

#include <stdint.h>

typedef struct ts_server ts_server;

/* Both NULL: plain HTTP. Otherwise PEM certificate chain and private key. */
ts_server *ts_server_start(const char *cert_file, const char *key_file);
uint16_t ts_server_port(const ts_server *server);
/* TCP connections accepted so far. */
uint32_t ts_server_connections(const ts_server *server);
/* TLS connections that resumed an earlier session. */
uint32_t ts_server_resumed_sessions(const ts_server *server);
void ts_server_stop(ts_server *server);

#endif
