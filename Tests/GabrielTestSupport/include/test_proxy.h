#ifndef TEST_PROXY_H
#define TEST_PROXY_H

#include <stdbool.h>
#include <stdint.h>

/* A TCP proxy on 127.0.0.1 in front of a test server, for network changes. Each
 * connection to it gets its own connection to the target port, and bytes are
 * copied both ways. ts_proxy_go_silent makes every open connection silent, as a
 * network that is gone without a word: no byte is copied any more and none is
 * closed, so neither end learns of it. Connections made after it work. */
typedef struct ts_proxy ts_proxy;

ts_proxy *ts_proxy_start(uint16_t target_port);
uint16_t ts_proxy_port(const ts_proxy *proxy);
/* Connections accepted so far. */
uint32_t ts_proxy_connections(const ts_proxy *proxy);
void ts_proxy_go_silent(ts_proxy *proxy);
void ts_proxy_stop(ts_proxy *proxy);

#endif
