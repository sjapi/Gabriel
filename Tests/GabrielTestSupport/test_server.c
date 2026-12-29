#include "test_server.h"

#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <nghttp2/nghttp2.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/sha.h>
#include <openssl/ssl.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
#include <zlib.h>

/* HTTP/3 needs ngtcp2 and nghttp3, which the release zips of 0.1.0 do not have */
#if __has_include(<ngtcp2/ngtcp2.h>) && __has_include(<nghttp3/nghttp3.h>)
#define TS_HTTP3 1
#include <nghttp3/nghttp3.h>
#include <ngtcp2/ngtcp2.h>
#include <ngtcp2/ngtcp2_crypto.h>
#include <ngtcp2/ngtcp2_crypto_ossl.h>
#include <openssl/rand.h>
#else
#define TS_HTTP3 0
#endif

#define MAX_CONNS 256

struct ts_server {
    int listen_fd;
    uint16_t port;
    SSL_CTX *tls;
    pthread_t acceptor;
    atomic_bool stopping;
    atomic_uint accepted;
    atomic_uint resumed;
    atomic_uint hits[64];          /* per key, for /flaky and /retry-after */
    atomic_uint ws_pongs;          /* PONG frames received by /ws */
    atomic_uint ws_pings;          /* PING frames received by /ws */
    atomic_int ws_close_code;      /* status code of the last CLOSE frame /ws received */
    atomic_int ws_open;            /* /ws connections currently open */
    atomic_int endless_open;       /* /endless responses still being sent */
    atomic_int tls_delay_ms;       /* wait this long before each TCP TLS handshake */
    pthread_mutex_t lock;
    pthread_cond_t idle;
    pthread_cond_t barrier;        /* /barrier: signalled on every arrival */
    unsigned barrier_arrived;      /* requests that reached /barrier, guarded by lock */
    int fds[MAX_CONNS];
    int active;

    /* HTTP/3 */
    bool h3;                       /* the QUIC thread runs */
    bool h3_blackhole;             /* drop every UDP packet */
    _Atomic uint64_t h3_refuse_at; /* h3_now() at which the UDP socket closes; 0: never */
    int udp_fd;
    struct sockaddr_storage udp_addr; /* 127.0.0.1, or ::1 (ts_server_start_http3 with ipv6) */
    socklen_t udp_addr_len;
    SSL_CTX *h3_tls;
    pthread_t h3_thread;
    atomic_uint h3_accepted;
    atomic_uint h3_resumed;        /* QUIC handshakes that resumed a TLS session */
    atomic_uint h3_requests;       /* requests received over HTTP/3 */
    atomic_uint h3_closed;         /* CONNECTION_CLOSE frames sent */
    atomic_bool h3_close_all;      /* ts_server_h3_close_connections: close every connection */
    int h3_wake[2];                /* a worker writes a byte when it finishes */
    int h3_workers;                /* running jobs, guarded by lock */
    struct h3_job *h3_done;        /* finished jobs, guarded by lock */
    struct h3_conn *h3_conns;      /* QUIC thread only */
    uint64_t h3_serial;            /* QUIC thread only */
};

typedef struct conn {
    ts_server *server;
    int fd;
    SSL *ssl;
    char *buf;
    size_t len, cap;
    bool slow;                     /* fill reads at SLOW_RATE on average (/ws?slow) */
    double slow_start;             /* when the slow reading started (monotonic seconds) */
    size_t slow_bytes;             /* bytes read since then */
    bool capture;                  /* HTTP/2: conn_write collects the HTTP/1.1 response in out */
    const char *trailers;          /* trailer lines of a chunked request body, for /echo-trailers */
    char *out;
    size_t out_len, out_cap;
} conn;

/* ---- I/O ---------------------------------------------------------------- */

#define SLOW_RATE (2.5 * (1 << 20)) /* bytes per second a /ws?slow server reads */

static double now_seconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static long conn_read(conn *c, void *p, size_t n) {
    if (c->ssl) {
        int r = SSL_read(c->ssl, p, (int)n);
        return r > 0 ? r : -1;
    }
    ssize_t r = recv(c->fd, p, n, 0);
    return r > 0 ? r : -1;
}

static void append(char **buf, size_t *len, size_t *cap, const void *p, size_t n) {
    if (*len + n + 1 > *cap) {
        while (*len + n + 1 > *cap) *cap = *cap ? *cap * 2 : 1024;
        *buf = realloc(*buf, *cap);
    }
    memcpy(*buf + *len, p, n);
    *len += n;
    (*buf)[*len] = 0;
}

static bool conn_write(conn *c, const void *p, size_t n) {
    if (c->capture) {
        append(&c->out, &c->out_len, &c->out_cap, p, n);
        return true;
    }
    const char *s = p;
    while (n) {
        long w;
        if (c->ssl) {
            int r = SSL_write(c->ssl, s, (int)n);
            w = r > 0 ? r : -1;
        } else {
            w = send(c->fd, s, n, 0);
        }
        if (w <= 0) return false;
        s += w;
        n -= (size_t)w;
    }
    return true;
}

static bool fill(conn *c) {
    if (c->len == c->cap) {
        c->cap = c->cap ? c->cap * 2 : 16384;
        c->buf = realloc(c->buf, c->cap);
    }
    size_t room = c->cap - c->len;
    if (c->slow) {
        /* paced by the clock, not by sleeps: a busy machine oversleeps, and the
           rate would drop with it */
        if (room > 65536) room = 65536;
        double wait = c->slow_start + (double)c->slow_bytes / SLOW_RATE - now_seconds();
        if (wait > 0) usleep((useconds_t)(wait * 1e6));
    }
    long r = conn_read(c, c->buf + c->len, room);
    if (r <= 0) return false;
    if (c->slow) c->slow_bytes += (size_t)r;
    c->len += (size_t)r;
    return true;
}

static void consume(conn *c, size_t n) {
    memmove(c->buf, c->buf + n, c->len - n);
    c->len -= n;
}

static bool sleep_ms(ts_server *s, int ms) {
    for (int t = 0; t < ms; t += 5) {
        if (atomic_load(&s->stopping)) return false;
        usleep(5000);
    }
    return true;
}

/* ---- responses ---------------------------------------------------------- */

static const char *reason(int status) {
    switch (status) {
    case 200: return "OK";
    case 201: return "Created";
    case 204: return "No Content";
    case 302: return "Found";
    case 304: return "Not Modified";
    case 400: return "Bad Request";
    case 404: return "Not Found";
    case 500: return "Internal Server Error";
    case 504: return "Gateway Timeout";
    default: return "Status";
    }
}

static bool respond(conn *c, int status, const char *extra, const void *body, size_t len, bool head, bool close) {
    char h[1024];
    int n = snprintf(h, sizeof h, "HTTP/1.1 %d %s\r\nContent-Length: %zu\r\nConnection: %s\r\n%s\r\n", status,
                     reason(status), len, close ? "close" : "keep-alive", extra ? extra : "");
    if (!conn_write(c, h, (size_t)n)) return false;
    return head || !len || conn_write(c, body, len);
}

static bool respond_text(conn *c, int status, const char *text, bool head) {
    return respond(c, status, "Content-Type: text/plain\r\n", text, strlen(text), head, false);
}

/* ---- request handling --------------------------------------------------- */

static const char *header_value(const char *headers, const char *name, size_t *len) {
    size_t nl = strlen(name);
    for (const char *p = headers; p && *p;) {
        const char *eol = strstr(p, "\r\n");
        if (!eol) break;
        if ((size_t)(eol - p) > nl && !strncasecmp(p, name, nl) && p[nl] == ':') {
            const char *v = p + nl + 1;
            while (*v == ' ') v++;
            *len = (size_t)(eol - v);
            return v;
        }
        p = eol + 2;
    }
    return NULL;
}

static bool handle(conn *c, const char *method, const char *path, const char *headers, const char *body,
                   size_t body_len) {
    bool head = !strcmp(method, "HEAD");
    int arg = 0, arg2 = 0;

    if (!strcmp(path, "/get")) {
        char out[256];
        snprintf(out, sizeof out, "%s %s", method, path);
        return respond_text(c, 200, out, head);
    }
    if (!strncmp(path, "/target", 7)) return respond_text(c, 200, path, head);
    char token[128];
    if (sscanf(path, "/auth/%127s", token) == 1) {
        size_t al = 0;
        const char *auth = header_value(headers, "Authorization", &al);
        char want[160];
        snprintf(want, sizeof want, "Bearer %s", token);
        if (auth && al == strlen(want) && !strncmp(auth, want, al)) return respond_text(c, 200, "ok", head);
        return respond(c, 401, "WWW-Authenticate: Bearer\r\n", "unauthorized", 12, head, false);
    }
    int key = 0;
    if (sscanf(path, "/flaky/%d/%d", &key, &arg) == 2 && key >= 0 && key < 64) {
        unsigned n = atomic_fetch_add(&c->server->hits[key], 1) + 1;
        char out[32];
        snprintf(out, sizeof out, "attempt %u", n);
        return respond_text(c, n <= (unsigned)arg ? 503 : 200, out, head);
    }
    if (sscanf(path, "/seen/%d/%d", &key, &arg) == 2 && key >= 0 && key < 64) {
        atomic_fetch_add(&c->server->hits[key], 1); /* tells the test the request has arrived */
        if (!sleep_ms(c->server, arg)) return false;
        return respond_text(c, 200, "ok", head);
    }
    if (sscanf(path, "/retry-after/%d/%d", &key, &arg) == 2 && key >= 0 && key < 64) {
        if (atomic_fetch_add(&c->server->hits[key], 1) == 0) {
            char extra[64];
            snprintf(extra, sizeof extra, "Retry-After: %d\r\n", arg);
            return respond(c, 429, extra, "slow down", 9, head, false);
        }
        return respond_text(c, 200, "ok", head);
    }
    if (!strcmp(path, "/json")) {
        const char *j = "{\"id\":42,\"full_name\":\"Anna\",\"created_at\":\"2026-12-05T10:00:00Z\"}";
        return respond(c, 200, "Content-Type: application/json\r\n", j, strlen(j), head, false);
    }
    if (!strcmp(path, "/method")) return respond_text(c, 200, method, head);
    if (!strcmp(path, "/echo")) {
        size_t tl = 0;
        const char *type = header_value(headers, "Content-Type", &tl);
        char extra[256] = "";
        if (type) snprintf(extra, sizeof extra, "Content-Type: %.*s\r\n", (int)tl, type);
        return respond(c, 200, extra, body, body_len, head, false);
    }
    if (!strcmp(path, "/headers")) return respond(c, 200, NULL, headers, strlen(headers), head, false);
    if (!strcmp(path, "/tls")) { /* the TLS version of this connection */
        const char *v = c->ssl ? SSL_get_version(c->ssl) : "none";
        return respond(c, 200, NULL, v, strlen(v), head, false);
    }
    if (!strcmp(path, "/echo-trailers")) {
        const char *t = c->trailers ? c->trailers : "";
        return respond(c, 200, NULL, t, strlen(t), head, false);
    }
    if (!strcmp(path, "/headers-out"))
        return respond(c, 200, "X-Custom: hello\r\nX-Multi: a\r\nX-Multi: b\r\n", "ok", 2, head, false);
    if (sscanf(path, "/status/%d", &arg) == 1) {
        if (arg == 204 || arg == 304) return respond(c, arg, NULL, NULL, 0, true, false);
        char out[64];
        snprintf(out, sizeof out, "status %d", arg);
        return respond_text(c, arg, out, head);
    }
    if (!strncmp(path, "/redirect-to?", 13)) { /* 302 to the URL after "?" */
        char loc[600];
        snprintf(loc, sizeof loc, "Location: %s\r\n", path + 13);
        return respond(c, 302, loc, NULL, 0, head, false);
    }
    if (sscanf(path, "/redirect-code/%d?", &arg) == 1 && arg >= 300 && arg < 400 && strchr(path, '?')) {
        char loc[600]; /* <code> to the URL after "?" */
        snprintf(loc, sizeof loc, "Location: %s\r\n", strchr(path, '?') + 1);
        if (arg == 304) return respond(c, arg, loc, NULL, 0, true, false);
        return respond(c, arg, loc, "moved", 5, head, false);
    }
    if (!strcmp(path, "/trailer-location")) { /* 301 without Location, but a Location trailer */
        const char *r = "HTTP/1.1 301 Moved\r\nTransfer-Encoding: chunked\r\nTrailer: Location\r\n\r\n"
                        "5\r\nmoved\r\n0\r\nLocation: /get\r\n\r\n";
        return conn_write(c, r, strlen(r));
    }
    if (!strcmp(path, "/trailers")) { /* chunked "hello", then two trailers */
        const char *r = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTrailer: X-One, X-Two\r\n\r\n"
                        "5\r\nhello\r\n0\r\nX-One: 1\r\nX-Two: 2\r\n\r\n";
        return conn_write(c, r, strlen(r));
    }
    if (!strcmp(path, "/trailers-only")) { /* an empty chunked body, then a trailer */
        const char *r = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTrailer: X-One\r\n\r\n"
                        "0\r\nX-One: 1\r\n\r\n";
        return conn_write(c, r, strlen(r));
    }
    if (!strncmp(path, "/redirect-gzip?", 15)) { /* 302 whose gzip body does not decode */
        char extra[640];
        snprintf(extra, sizeof extra, "Location: %s\r\nContent-Encoding: gzip\r\n", path + 15);
        return respond(c, 302, extra, "not gzip at all", 15, head, false);
    }
    if (!strncmp(path, "/redirect-endless?", 18)) { /* 302 with a body that never ends, then close */
        char h[700], piece[16384];
        snprintf(h, sizeof h, "HTTP/1.1 302 Found\r\nLocation: %s\r\nConnection: close\r\n\r\n", path + 18);
        memset(piece, 'x', sizeof piece);
        bool ok = conn_write(c, h, strlen(h));
        while (ok && !head) ok = conn_write(c, piece, sizeof piece) && sleep_ms(c->server, 1);
        return false;
    }
    if (!strcmp(path, "/request")) { /* method, header lines, blank line, body */
        size_t ml = strlen(method), hl = strlen(headers);
        char *out = malloc(ml + 2 + hl + 2 + body_len);
        memcpy(out, method, ml);
        memcpy(out + ml, "\r\n", 2);
        memcpy(out + ml + 2, headers, hl);
        memcpy(out + ml + 2 + hl, "\r\n", 2);
        if (body_len) memcpy(out + ml + 4 + hl, body, body_len);
        bool ok = respond(c, 200, NULL, out, ml + 4 + hl + body_len, head, false);
        free(out);
        return ok;
    }
    if (sscanf(path, "/redirect/%d", &arg) == 1) {
        char loc[128];
        if (arg > 1) snprintf(loc, sizeof loc, "Location: /redirect/%d\r\n", arg - 1);
        else snprintf(loc, sizeof loc, "Location: /get\r\n");
        return respond(c, 302, loc, NULL, 0, head, false);
    }
    if (sscanf(path, "/bytes/%d", &arg) == 1 && arg >= 0) {
        unsigned char *data = malloc((size_t)arg + 1);
        for (int i = 0; i < arg; i++) data[i] = (unsigned char)((i * 31) % 251);
        bool ok = respond(c, 200, "Content-Type: application/octet-stream\r\n", data, (size_t)arg, head, false);
        free(data);
        return ok;
    }
    if (!strcmp(path, "/hang")) {   /* never answers; the request ends with the client or the server */
        while (sleep_ms(c->server, 1000)) {}
        return false;
    }
    if (sscanf(path, "/barrier/%d", &arg) == 1) {   /* proves that n requests are in flight together */
        ts_server *s = c->server;
        struct timespec until;
        clock_gettime(CLOCK_REALTIME, &until);
        until.tv_sec += 20;
        pthread_mutex_lock(&s->lock);
        s->barrier_arrived++;
        pthread_cond_broadcast(&s->barrier);
        while (s->barrier_arrived < (unsigned)arg && !atomic_load(&s->stopping) &&
               pthread_cond_timedwait(&s->barrier, &s->lock, &until) == 0) {}
        bool reached = s->barrier_arrived >= (unsigned)arg;
        pthread_mutex_unlock(&s->lock);
        return respond_text(c, reached ? 200 : 504, reached ? "ok" : "barrier not reached", head);
    }
    if (sscanf(path, "/delay/%d", &arg) == 1) {
        if (!sleep_ms(c->server, arg)) return false;
        const char *to = strchr(path, '?');
        if (to) { /* then a 302 to the URL after "?" */
            char loc[600];
            snprintf(loc, sizeof loc, "Location: %s\r\n", to + 1);
            return respond(c, 302, loc, NULL, 0, head, false);
        }
        return respond_text(c, 200, "ok", head);
    }
    if (sscanf(path, "/stream/%d", &arg) == 1) {
        const char *h = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: text/plain\r\n\r\n";
        if (!conn_write(c, h, strlen(h))) return false;
        for (int i = 0; i < arg; i++) {
            char chunk[64], frame[96];
            int cl = snprintf(chunk, sizeof chunk, "chunk-%d\n", i);
            int fl = snprintf(frame, sizeof frame, "%x\r\n%s\r\n", cl, chunk);
            if (!conn_write(c, frame, (size_t)fl) || !sleep_ms(c->server, 30)) return false;
        }
        return conn_write(c, "0\r\n\r\n", 5);
    }
    if (!strcmp(path, "/sse")) { /* server-sent events, cut into chunks at awkward places */
        static const char *const pieces[] = {
            "\xEF\xBB\xBF: a comment, then the first event\n",
            "event: greet\nid: 1\ndata: hel", "lo\n\n",
            "data: line one\ndata: line two\n\n",
            "data:no space\r\n\r", "\n",
            "data: cr only\r\r",
            "event: empty\n\n",            /* no data: not dispatched */
            "retry: 2500\nid\ndata\n\n", /* id with no value clears it; an empty data line */
            "data: unfinished",               /* no blank line before the end: dropped */
        };
        const char *h = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: text/event-stream\r\n\r\n";
        if (!conn_write(c, h, strlen(h))) return false;
        for (size_t i = 0; i < sizeof pieces / sizeof *pieces; i++) {
            char frame[160];
            int fl = snprintf(frame, sizeof frame, "%zx\r\n%s\r\n", strlen(pieces[i]), pieces[i]);
            if (!conn_write(c, frame, (size_t)fl) || !sleep_ms(c->server, 5)) return false;
        }
        return conn_write(c, "0\r\n\r\n", 5);
    }
    if (sscanf(path, "/endless/%d/%d", &arg, &arg2) == 2) { /* a body that never ends */
        char h[160], frame[1100], piece[1032];
        snprintf(h, sizeof h, "HTTP/1.1 %d %s\r\nTransfer-Encoding: chunked\r\nContent-Type: %s\r\n\r\n", arg,
                 reason(arg), arg == 200 ? "text/event-stream" : "text/plain");
        if (!conn_write(c, h, strlen(h))) return false;
        atomic_fetch_add(&c->server->endless_open, 1);
        bool ok = true;
        for (unsigned i = 0; ok; i++) {
            if (arg == 200) {
                snprintf(piece, sizeof piece, "data: tick %u\n\n", i);
            } else {
                memset(piece, 'x', 1024);
                piece[1024] = 0;
            }
            int fl = snprintf(frame, sizeof frame, "%zx\r\n%s\r\n", strlen(piece), piece);
            ok = conn_write(c, frame, (size_t)fl) && sleep_ms(c->server, arg2);
        }
        atomic_fetch_sub(&c->server->endless_open, 1);
        return false;
    }
    if (!strcmp(path, "/gzip")) {
        char plain[1200] = "";
        for (int i = 0; i < 100; i++) strcat(plain, "hello gzip ");
        unsigned char out[2048];
        z_stream z;
        memset(&z, 0, sizeof z);
        deflateInit2(&z, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 31, 8, Z_DEFAULT_STRATEGY);
        z.next_in = (unsigned char *)plain;
        z.avail_in = (uInt)strlen(plain);
        z.next_out = out;
        z.avail_out = sizeof out;
        deflate(&z, Z_FINISH);
        size_t n = sizeof out - z.avail_out;
        deflateEnd(&z);
        return respond(c, 200, "Content-Encoding: gzip\r\nContent-Type: text/plain\r\n", out, n, head, false);
    }
    if (!strcmp(path, "/close")) {
        respond(c, 200, NULL, "ok", 2, head, true);
        return false;
    }
    if (!strcmp(path, "/drop")) { /* promises keep-alive, then closes */
        respond_text(c, 200, "ok", head);
        return false;
    }
    if (!strcmp(path, "/truncate")) { /* announces 100 bytes, sends 10, closes */
        const char *h = "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n0123456789";
        conn_write(c, h, strlen(h));
        return false;
    }
    if (!strcmp(path, "/garbage")) {
        conn_write(c, "garbage\r\n\r\n", 11);
        return false;
    }
    if (!strcmp(path, "/empty")) return false; /* closes without a response */
    if (!strncmp(path, "/ws-reject", 10))
        return respond(c, 401, "WWW-Authenticate: Bearer\r\n", "no socket for you", 17, head, false);
    return respond_text(c, 404, "not found", head);
}

/* ---- WebSocket (RFC 6455) ------------------------------------------------- */

/* Sends one unmasked frame. */
static bool ws_send(conn *c, int opcode, bool fin, const void *payload, size_t len) {
    unsigned char h[10];
    size_t n = 2;
    h[0] = (unsigned char)((fin ? 0x80 : 0) | opcode);
    if (len < 126) {
        h[1] = (unsigned char)len;
    } else if (len <= 0xffff) {
        h[1] = 126;
        h[2] = (unsigned char)(len >> 8);
        h[3] = (unsigned char)len;
        n = 4;
    } else {
        h[1] = 127;
        for (int i = 0; i < 8; i++) h[2 + i] = (unsigned char)((uint64_t)len >> (56 - 8 * i));
        n = 10;
    }
    return conn_write(c, h, n) && (!len || conn_write(c, payload, len));
}

static bool ws_send_close(conn *c, int code, const char *reason) {
    unsigned char p[125] = {(unsigned char)(code >> 8), (unsigned char)code};
    size_t rl = strlen(reason);
    if (rl > 123) rl = 123;
    memcpy(p + 2, reason, rl);
    return ws_send(c, 0x8, true, p, rl + 2);
}

/* Reads one masked client frame; the payload stays valid until the next call. */
static bool ws_read(conn *c, int *opcode, bool *fin, unsigned char **payload, size_t *len, size_t *consumed) {
    if (*consumed) consume(c, *consumed);
    *consumed = 0;
    while (c->len < 2) if (!fill(c)) return false;
    unsigned char *b = (unsigned char *)c->buf;
    size_t need = 2;
    uint64_t n = b[1] & 0x7f;
    if (n == 126) need += 2;
    else if (n == 127) need += 8;
    need += 4; /* mask */
    while (c->len < need) if (!fill(c)) return false;
    b = (unsigned char *)c->buf;
    if (n == 126) n = (uint64_t)b[2] << 8 | b[3];
    else if (n == 127) {
        n = 0;
        for (int i = 0; i < 8; i++) n = n << 8 | b[2 + i];
    }
    if (n > 64u << 20) return false;
    while (c->len < need + n) if (!fill(c)) return false;
    b = (unsigned char *)c->buf;
    *opcode = b[0] & 0x0f;
    *fin = (b[0] & 0x80) != 0;
    unsigned char *mask = b + need - 4;
    *payload = b + need;
    for (uint64_t i = 0; i < n; i++) (*payload)[i] ^= mask[i % 4];
    *len = (size_t)n;
    *consumed = need + (size_t)n;
    return true;
}

static void ws_loop(conn *c, const char *path, const char *headers);

/* /ws: echoes every message back as one frame and answers PINGs. Options in the query:
 *   ping       send a PING "hello" first (PONGs are counted, ts_server_ws_pongs)
 *   headers    send the handshake request header lines as the first text message
 *   fragments  send "Hello, fragmented wörld" as three frames with a PING between them,
 *              the "ö" split between two frames
 *   badutf8    send a text message that is not UTF-8
 *   badreason  start the close handshake with code 1000 and a reason that is not UTF-8
 *   close=<n>  start the close handshake with code n and reason "bye"
 *   close1byte start the close handshake with a 1-byte payload (invalid)
 *   silent     never answer PINGs
 *   drop       close the connection right after the handshake, without a CLOSE frame
 *   slow       read 2.5 MiB/s, in reads of up to 64 KiB
 *   noread     stop reading after the handshake (keeps the connection for up to 30 s)
 *   deaf       record a CLOSE frame but neither answer it nor close the connection
 *   badaccept  answer the handshake with a wrong Sec-WebSocket-Accept
 *   noupgrade  answer the handshake without "Upgrade: websocket"
 *   auth=<t>   answer 401 unless the handshake has "Authorization: Bearer <t>" (t ends at '&')
 * The status code of the client's CLOSE frame is recorded (ts_server_ws_close_code), and
 * PINGs received are counted (ts_server_ws_pings). */
static void ws_serve(conn *c, const char *path, const char *headers) {
    size_t kl = 0;
    const char *key = header_value(headers, "Sec-WebSocket-Key", &kl);
    if (!key || kl > 64) {
        respond_text(c, 400, "not a websocket handshake", false);
        return;
    }
    const char *auth = strstr(path, "auth=");
    if (auth) {
        size_t tl = strcspn(auth + 5, "&"), al = 0;
        const char *sent = header_value(headers, "Authorization", &al);
        if (!sent || al != tl + 7 || strncmp(sent, "Bearer ", 7) || strncmp(sent + 7, auth + 5, tl)) {
            respond(c, 401, "WWW-Authenticate: Bearer\r\n", "unauthorized", 12, false, false);
            return;
        }
    }
    char text[128];
    snprintf(text, sizeof text, "%.*s258EAFA5-E914-47DA-95CA-C5AB0DC85B11", (int)kl, key);
    unsigned char digest[SHA_DIGEST_LENGTH];
    SHA1((const unsigned char *)text, strlen(text), digest);
    unsigned char accept[64];
    EVP_EncodeBlock(accept, digest, SHA_DIGEST_LENGTH);
    if (strstr(path, "badaccept")) accept[0] = accept[0] == 'A' ? 'B' : 'A';
    char reply[256];
    int rn = snprintf(reply, sizeof reply,
                      "HTTP/1.1 101 Switching Protocols\r\n%sConnection: Upgrade\r\n"
                      "Sec-WebSocket-Accept: %s\r\n\r\n",
                      strstr(path, "noupgrade") ? "" : "Upgrade: websocket\r\n", accept);
    if (!conn_write(c, reply, (size_t)rn)) return;
    atomic_fetch_add(&c->server->ws_open, 1);
    ws_loop(c, path, headers);
    atomic_fetch_sub(&c->server->ws_open, 1);
}

static void ws_loop(conn *c, const char *path, const char *headers) {
    const char *query = strchr(path, '?');
    query = query ? query + 1 : "";
    if (strstr(query, "drop")) return;
    if (strstr(query, "noread")) {
        sleep_ms(c->server, 30000);
        return;
    }
    c->slow = strstr(query, "slow") != NULL;
    c->slow_start = now_seconds();
    if (c->slow) {
        /* a small, fixed receive buffer: the kernel grows it to megabytes on loopback, and
           a PING queued behind that much data would reach the reader seconds late */
        int size = 64 << 10;
        setsockopt(c->fd, SOL_SOCKET, SO_RCVBUF, &size, sizeof size);
    }
    bool silent = strstr(query, "silent") != NULL, deaf = strstr(query, "deaf") != NULL;
    int close_code = 0;
    const char *cl = strstr(query, "close=");
    if (cl) close_code = atoi(cl + 6);
    if (strstr(query, "ping") && !ws_send(c, 0x9, true, "hello", 5)) return;
    if (strstr(query, "headers") && !ws_send(c, 0x1, true, headers, strlen(headers))) return;
    if (strstr(query, "badutf8") && !ws_send(c, 0x1, true, "ok\xff\xfe", 4)) return;
    if (strstr(query, "fragments")) {
        if (!ws_send(c, 0x1, false, "Hello, ", 7) || !ws_send(c, 0x9, true, "mid", 3) ||
            !ws_send(c, 0x0, false, "fragmented w\xc3", 13) || !ws_send(c, 0x0, true, "\xb6rld", 4))
            return;
    }
    bool close_sent = false;
    if (close_code) {
        if (!ws_send_close(c, close_code, "bye")) return;
        close_sent = true;
    } else if (strstr(query, "badreason")) {
        if (!ws_send(c, 0x8, true, "\x03\xe8\xff", 3)) return;
        close_sent = true;
    } else if (strstr(query, "close1byte")) {
        if (!ws_send(c, 0x8, true, "\x03", 1)) return;
        close_sent = true;
    }

    char *msg = NULL;
    size_t msg_len = 0, msg_cap = 0, consumed = 0;
    int msg_opcode = 0;
    int opcode;
    bool fin;
    unsigned char *payload;
    size_t len;
    while (ws_read(c, &opcode, &fin, &payload, &len, &consumed)) {
        if (opcode == 0x1 || opcode == 0x2 || opcode == 0x0) {
            if (opcode) {
                msg_opcode = opcode;
                msg_len = 0;
            }
            append(&msg, &msg_len, &msg_cap, payload, len);
            if (fin && !ws_send(c, msg_opcode, true, msg ? msg : "", msg_len)) break;
        } else if (opcode == 0x9) {
            atomic_fetch_add(&c->server->ws_pings, 1);
            if (!silent && !ws_send(c, 0xA, true, payload, len)) break;
        } else if (opcode == 0xA) {
            atomic_fetch_add(&c->server->ws_pongs, 1);
        } else if (opcode == 0x8) {
            atomic_store(&c->server->ws_close_code, len >= 2 ? payload[0] << 8 | payload[1] : 1005);
            if (deaf) continue;
            if (!close_sent) ws_send(c, 0x8, true, payload, len >= 2 ? 2 : 0);
            break;
        }
    }
    free(msg);
}

/* Reads a chunked request body into *body and its trailer lines into *trailers. */
static bool read_chunked(conn *c, char **body, size_t *body_len, char **trailers) {
    size_t cap = 0, tlen = 0, tcap = 0;
    append(trailers, &tlen, &tcap, "", 0);
    for (;;) {
        char *eol;
        while (!(eol = c->len ? memmem(c->buf, c->len, "\r\n", 2) : NULL))
            if (!fill(c)) return false;
        size_t n = strtoul(c->buf, NULL, 16);
        consume(c, (size_t)(eol - c->buf) + 2);
        if (!n) break;
        while (c->len < n + 2)
            if (!fill(c)) return false;
        append(body, body_len, &cap, c->buf, n);
        consume(c, n + 2);
    }
    for (;;) { /* trailer lines up to a blank line */
        char *eol;
        while (!(eol = c->len ? memmem(c->buf, c->len, "\r\n", 2) : NULL))
            if (!fill(c)) return false;
        size_t n = (size_t)(eol - c->buf) + 2;
        if (n == 2) {
            consume(c, 2);
            return true;
        }
        append(trailers, &tlen, &tcap, c->buf, n);
        consume(c, n);
    }
}

/* Reads and serves requests until the peer closes or keep-alive ends. */
static void serve(conn *c) {
    for (;;) {
        char *end;
        while (!(end = c->len ? memmem(c->buf, c->len, "\r\n\r\n", 4) : NULL)) {
            if (c->len > 1 << 20 || !fill(c)) return;
        }
        size_t head_len = (size_t)(end - c->buf) + 4;
        char *head = malloc(head_len + 1);
        memcpy(head, c->buf, head_len);
        head[head_len] = 0;
        consume(c, head_len);

        char method[16] = "", path[512] = "";
        sscanf(head, "%15s %511s", method, path);
        char *headers = strstr(head, "\r\n") + 2;
        size_t cl_len = 0, body_len = 0;
        const char *cl = header_value(headers, "Content-Length", &cl_len);
        if (cl) body_len = (size_t)strtoull(cl, NULL, 10);
        if (!strncmp(path, "/early/", 7)) { /* answers before reading the request body */
            int code = atoi(path + 7);
            free(head);
            if (code == 204) { /* no body, and no Content-Length */
                bool sent = conn_write(c, "HTTP/1.1 204 No Content\r\n\r\n", 27);
                while (sent && fill(c)) c->len = 0;
                return;
            }
            bool sent = respond(c, code, code >= 300 && code < 400 ? "Location: /method\r\n" : NULL, "early", 5, true,
                                false) &&
                        sleep_ms(c->server, 1000) && conn_write(c, "early", 5);
            while (sent && fill(c)) c->len = 0; /* the body, until the client closes */
            return;
        }
        size_t ex_len = 0;
        if (header_value(headers, "Expect", &ex_len)) conn_write(c, "HTTP/1.1 100 Continue\r\n\r\n", 25);

        size_t te_len = 0;
        const char *te = header_value(headers, "Transfer-Encoding", &te_len);
        char *body = NULL, *trailers = NULL;
        if (te && te_len == 7 && !strncasecmp(te, "chunked", 7)) {
            if (!read_chunked(c, &body, &body_len, &trailers)) {
                free(head);
                free(body);
                free(trailers);
                return;
            }
            if (!body) body = calloc(1, 1);
        } else {
            while (c->len < body_len) {
                if (!fill(c)) { free(head); return; }
            }
            body = malloc(body_len + 1);
            memcpy(body, c->buf, body_len);
            consume(c, body_len);
        }
        c->trailers = trailers;

        /* keep only the header lines for /headers */
        char *blank = strstr(headers, "\r\n\r\n");
        if (blank) blank[2] = 0;
        if (!strncmp(path, "/ws", 3) && strncmp(path, "/ws-reject", 10)) {
            ws_serve(c, path, headers);
            free(head);
            free(body);
            free(trailers);
            return;
        }
        bool keep = handle(c, method, path, headers, body, body_len);
        free(head);
        free(body);
        free(trailers);
        c->trailers = NULL;
        if (!keep) return;
    }
}

/* ---- HTTP/2 --------------------------------------------------------------- */

/* Each HTTP/2 stream is served by the same routes: once its request is
 * complete, a worker thread runs handle() into a buffer, and the connection
 * thread sends that HTTP/1.1 response as HTTP/2 headers and data. Streams of
 * one connection are therefore served concurrently (a /delay does not hold up
 * the others), but each response body is sent in one piece once it is ready.
 *
 * Routes only for HTTP/2, answered on the connection thread:
 *   /h2/rst/<key>/<code>       RST_STREAM with <code>, no response
 *   /h2/refuse/<key>/<n>       RST_STREAM REFUSED_STREAM for the first n requests,
 *                              then 200 "attempt <i>: <request body>"
 *   /h2/goaway/<key>/<code>    first request: GOAWAY with <code> and a last stream id
 *                              below this stream (so it was not processed); then 200 "attempt <i>"
 *   /h2/goaway-after           200 "ok", then GOAWAY NO_ERROR naming this stream as the last
 *   /h2/reset-body             headers and 20000 of 100000 body bytes, then RST_STREAM INTERNAL_ERROR
 *   /h2/hold-body/<n>          headers and the n bytes of /bytes/<n>, then the stream stays open
 *                              without more data until the client resets it
 *   /h2/big-header/<n>         200 with an X-Big header of n 'a' characters
 *   /h2/trailers               200 "hello", then the trailers x-one: 1 and x-two: 2
 */

typedef struct h2_stream {
    char method[16], path[512];
    char *headers, *body, *out;    /* request header lines, request body, response body */
    size_t headers_len, headers_cap, body_len, body_cap, out_len, out_cap, sent;
    size_t reset_at;               /* nonzero: reset the stream after this many body bytes */
    bool hold;                     /* keep the stream open after the body instead of ending it */
    bool trailers;                 /* end the stream with trailers instead of the last DATA frame */
} h2_stream;

/* A stream's request, handled by a worker thread. */
typedef struct h2_job {
    struct h2_job *next;
    struct h2_conn *h2;
    int32_t stream_id;
    char method[16], path[512];
    char *headers, *body, *out;
    size_t body_len, out_len;
} h2_job;

/* One HTTP/2 connection: state shared between its thread and its workers. */
typedef struct h2_conn {
    conn *c;
    nghttp2_session *session;
    pthread_mutex_t lock;
    pthread_cond_t idle;
    h2_job *done;                  /* finished jobs, guarded by lock */
    int workers;                   /* running jobs, guarded by lock */
    int wake[2];                   /* a worker writes a byte when it finishes */
} h2_conn;

static void h2_stream_free(h2_stream *st) {
    free(st->headers);
    free(st->body);
    free(st->out);
    free(st);
}

static void h2_job_free(h2_job *job) {
    free(job->headers);
    free(job->body);
    free(job->out);
    free(job);
}

static nghttp2_ssize h2_send(nghttp2_session *session, const uint8_t *data, size_t length, int flags, void *user) {
    (void)session, (void)flags;
    h2_conn *h = user;
    return conn_write(h->c, data, length) ? (nghttp2_ssize)length : NGHTTP2_ERR_CALLBACK_FAILURE;
}

static int h2_begin_headers(nghttp2_session *session, const nghttp2_frame *frame, void *user) {
    (void)user;
    if (frame->hd.type != NGHTTP2_HEADERS || frame->headers.cat != NGHTTP2_HCAT_REQUEST) return 0;
    h2_stream *st = calloc(1, sizeof *st);
    append(&st->headers, &st->headers_len, &st->headers_cap, "", 0);
    nghttp2_session_set_stream_user_data(session, frame->hd.stream_id, st);
    return 0;
}

static int h2_header(nghttp2_session *session, const nghttp2_frame *frame, const uint8_t *name, size_t namelen,
                     const uint8_t *value, size_t valuelen, uint8_t flags, void *user) {
    (void)flags, (void)user;
    h2_stream *st = nghttp2_session_get_stream_user_data(session, frame->hd.stream_id);
    if (!st) return 0;
    if (namelen == 7 && !memcmp(name, ":method", 7)) {
        snprintf(st->method, sizeof st->method, "%.*s", (int)valuelen, value);
    } else if (namelen == 5 && !memcmp(name, ":path", 5)) {
        snprintf(st->path, sizeof st->path, "%.*s", (int)valuelen, value);
    } else if (namelen && name[0] != ':') {
        append(&st->headers, &st->headers_len, &st->headers_cap, name, namelen);
        append(&st->headers, &st->headers_len, &st->headers_cap, ": ", 2);
        append(&st->headers, &st->headers_len, &st->headers_cap, value, valuelen);
        append(&st->headers, &st->headers_len, &st->headers_cap, "\r\n", 2);
    }
    return 0;
}

static int h2_data(nghttp2_session *session, uint8_t flags, int32_t stream_id, const uint8_t *data, size_t len,
                   void *user) {
    (void)flags, (void)user;
    h2_stream *st = nghttp2_session_get_stream_user_data(session, stream_id);
    if (st) append(&st->body, &st->body_len, &st->body_cap, data, len);
    return 0;
}

static nghttp2_ssize h2_read_body(nghttp2_session *session, int32_t stream_id, uint8_t *buf, size_t length,
                                  uint32_t *flags, nghttp2_data_source *source, void *user) {
    (void)user;
    h2_stream *st = source->ptr;
    size_t end = st->reset_at ? st->reset_at : st->out_len;
    if (st->sent == end && st->reset_at) return NGHTTP2_ERR_TEMPORAL_CALLBACK_FAILURE; /* RST_STREAM INTERNAL_ERROR */
    if (st->sent == end && st->hold) return NGHTTP2_ERR_DEFERRED; /* never resumed */
    size_t n = end - st->sent < length ? end - st->sent : length;
    memcpy(buf, st->out + st->sent, n);
    st->sent += n;
    if (st->sent == st->out_len && !st->hold) *flags |= NGHTTP2_DATA_FLAG_EOF;
    if (st->sent == st->out_len && st->trailers) {
        nghttp2_nv nva[2] = {{(uint8_t *)"x-one", (uint8_t *)"1", 5, 1, NGHTTP2_NV_FLAG_NONE},
                             {(uint8_t *)"x-two", (uint8_t *)"2", 5, 1, NGHTTP2_NV_FLAG_NONE}};
        *flags |= NGHTTP2_DATA_FLAG_NO_END_STREAM;
        nghttp2_submit_trailer(session, stream_id, nva, 2);
    }
    return (nghttp2_ssize)n;
}

/* A response captured from handle() (HTTP/1.1), split for HTTP/2 and HTTP/3. */
typedef struct split_response {
    int status;
    char status_text[8];
    char names[32][64];            /* lowercased; connection-specific headers left out */
    const char *values[32];
    size_t value_lens[32];
    size_t count;
} split_response;

/* Splits raw into r and appends the body, without any chunked encoding, to *out.
 * Returns false when raw is not a complete response head. */
static bool split_raw_response(const char *raw, size_t raw_len, split_response *r, char **out, size_t *out_len,
                               size_t *out_cap) {
    memset(r, 0, sizeof *r);
    const char *end = raw_len ? strstr(raw, "\r\n\r\n") : NULL;
    if (!end || sscanf(raw, "HTTP/1.1 %d", &r->status) != 1) return false;
    snprintf(r->status_text, sizeof r->status_text, "%d", r->status);
    bool chunked = false;
    for (const char *line = strstr(raw, "\r\n") + 2; line < end && r->count < 32;) {
        const char *eol = strstr(line, "\r\n"), *colon = memchr(line, ':', (size_t)(eol - line));
        if (colon && colon - line < 64) {
            size_t nl = (size_t)(colon - line);
            const char *v = colon + 1;
            while (*v == ' ') v++;
            char *name = r->names[r->count];
            for (size_t i = 0; i < nl; i++) name[i] = (char)tolower((unsigned char)line[i]);
            name[nl] = 0;
            if (!strcmp(name, "transfer-encoding")) chunked = true;
            /* connection-specific headers are not allowed in HTTP/2 and HTTP/3 */
            if (strcmp(name, "connection") && strcmp(name, "transfer-encoding") && strcmp(name, "keep-alive")) {
                r->values[r->count] = v;
                r->value_lens[r->count] = (size_t)(eol - v);
                r->count++;
            }
        }
        line = eol + 2;
    }
    const char *body = end + 4, *stop = raw + raw_len;
    if (chunked) {
        while (body < stop) {
            unsigned long n = strtoul(body, NULL, 16);
            const char *data = strstr(body, "\r\n");
            if (!n || !data) break;
            append(out, out_len, out_cap, data + 2, n);
            body = data + 2 + n + 2;
        }
    } else {
        append(out, out_len, out_cap, body, (size_t)(stop - body));
    }
    return true;
}

/* Turns the captured HTTP/1.1 response into an HTTP/2 response. */
static int h2_respond(nghttp2_session *session, int32_t stream_id, h2_stream *st, const char *raw, size_t raw_len) {
    split_response r;
    if (!split_raw_response(raw, raw_len, &r, &st->out, &st->out_len, &st->out_cap))
        return nghttp2_submit_rst_stream(session, NGHTTP2_FLAG_NONE, stream_id, NGHTTP2_INTERNAL_ERROR);
    nghttp2_nv nva[33];
    nva[0] = (nghttp2_nv){(uint8_t *)":status", (uint8_t *)r.status_text, 7, strlen(r.status_text),
                          NGHTTP2_NV_FLAG_NONE};
    for (size_t i = 0; i < r.count; i++)
        nva[i + 1] = (nghttp2_nv){(uint8_t *)r.names[i], (uint8_t *)r.values[i], strlen(r.names[i]),
                                  r.value_lens[i], NGHTTP2_NV_FLAG_NONE};
    nghttp2_data_provider2 provider = {.source.ptr = st, .read_callback = h2_read_body};
    return nghttp2_submit_response2(session, stream_id, nva, r.count + 1, st->out_len ? &provider : NULL);
}

static int h2_respond_text(nghttp2_session *session, int32_t stream_id, h2_stream *st, const char *text) {
    char raw[1024];
    int n = snprintf(raw, sizeof raw, "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n%s", text);
    return h2_respond(session, stream_id, st, raw, (size_t)n);
}

static void *h2_worker(void *arg) {
    h2_job *job = arg;
    h2_conn *h = job->h2;
    conn capture = {.server = h->c->server, .capture = true};
    handle(&capture, job->method, job->path, job->headers, job->body ? job->body : "", job->body_len);
    job->out = capture.out;
    job->out_len = capture.out_len;
    pthread_mutex_lock(&h->lock);
    job->next = h->done;
    h->done = job;
    h->workers--;
    (void)!write(h->wake[1], "x", 1);
    pthread_cond_broadcast(&h->idle);
    pthread_mutex_unlock(&h->lock);
    return NULL;
}

/* Routes that act on the HTTP/2 stream itself. Returns false when the path is not one. */
static bool h2_special(h2_conn *h, int32_t id, h2_stream *st) {
    nghttp2_session *session = h->session;
    atomic_uint *hits = h->c->server->hits;
    int key = 0, arg = 0;
    if (sscanf(st->path, "/h2/rst/%d/%d", &key, &arg) == 2 && key >= 0 && key < 64) {
        atomic_fetch_add(&hits[key], 1);
        nghttp2_submit_rst_stream(session, NGHTTP2_FLAG_NONE, id, (uint32_t)arg);
        return true;
    }
    if (sscanf(st->path, "/h2/refuse/%d/%d", &key, &arg) == 2 && key >= 0 && key < 64) {
        unsigned n = atomic_fetch_add(&hits[key], 1) + 1;
        if (n <= (unsigned)arg) {
            nghttp2_submit_rst_stream(session, NGHTTP2_FLAG_NONE, id, NGHTTP2_REFUSED_STREAM);
        } else {
            char text[512];
            snprintf(text, sizeof text, "attempt %u: %.*s", n, (int)(st->body_len < 400 ? st->body_len : 400),
                     st->body ? st->body : "");
            h2_respond_text(session, id, st, text);
        }
        return true;
    }
    if (sscanf(st->path, "/h2/goaway/%d/%d", &key, &arg) == 2 && key >= 0 && key < 64) {
        unsigned n = atomic_fetch_add(&hits[key], 1) + 1;
        if (n == 1) {
            nghttp2_submit_goaway(session, NGHTTP2_FLAG_NONE, id > 2 ? id - 2 : 0, (uint32_t)arg, NULL, 0);
        } else {
            char text[32];
            snprintf(text, sizeof text, "attempt %u", n);
            h2_respond_text(session, id, st, text);
        }
        return true;
    }
    if (!strcmp(st->path, "/h2/goaway-after")) {
        h2_respond_text(session, id, st, "ok");
        nghttp2_submit_goaway(session, NGHTTP2_FLAG_NONE, id, NGHTTP2_NO_ERROR, NULL, 0);
        return true;
    }
    if (!strcmp(st->path, "/h2/reset-body")) {
        for (int i = 0; i < 100000; i++) {
            unsigned char b = (unsigned char)((i * 31) % 251);
            append(&st->out, &st->out_len, &st->out_cap, &b, 1);
        }
        st->reset_at = 20000;
        nghttp2_nv status = {(uint8_t *)":status", (uint8_t *)"200", 7, 3, NGHTTP2_NV_FLAG_NONE};
        nghttp2_data_provider2 provider = {.source.ptr = st, .read_callback = h2_read_body};
        nghttp2_submit_response2(session, id, &status, 1, &provider);
        return true;
    }
    if (sscanf(st->path, "/h2/hold-body/%d", &arg) == 1 && arg > 0) {
        st->out = malloc((size_t)arg);
        for (int i = 0; i < arg; i++) st->out[i] = (char)((i * 31) % 251);
        st->out_len = st->out_cap = (size_t)arg;
        st->hold = true;
        nghttp2_nv status = {(uint8_t *)":status", (uint8_t *)"200", 7, 3, NGHTTP2_NV_FLAG_NONE};
        nghttp2_data_provider2 provider = {.source.ptr = st, .read_callback = h2_read_body};
        nghttp2_submit_response2(session, id, &status, 1, &provider);
        return true;
    }
    if (!strcmp(st->path, "/h2/trailers")) {
        append(&st->out, &st->out_len, &st->out_cap, "hello", 5);
        st->trailers = true;
        nghttp2_nv status = {(uint8_t *)":status", (uint8_t *)"200", 7, 3, NGHTTP2_NV_FLAG_NONE};
        nghttp2_data_provider2 provider = {.source.ptr = st, .read_callback = h2_read_body};
        nghttp2_submit_response2(session, id, &status, 1, &provider);
        return true;
    }
    if (sscanf(st->path, "/h2/big-header/%d", &arg) == 1 && arg > 0 && arg <= 1 << 20) {
        char *value = malloc((size_t)arg);
        memset(value, 'a', (size_t)arg);
        nghttp2_nv nva[2] = {{(uint8_t *)":status", (uint8_t *)"200", 7, 3, NGHTTP2_NV_FLAG_NONE},
                             {(uint8_t *)"x-big", (uint8_t *)value, 5, (size_t)arg, NGHTTP2_NV_FLAG_NONE}};
        nghttp2_submit_response2(session, id, nva, 2, NULL); /* nghttp2 copies the header block */
        free(value);
        return true;
    }
    return false;
}

static int h2_frame(nghttp2_session *session, const nghttp2_frame *frame, void *user) {
    h2_conn *h = user;
    if ((frame->hd.type != NGHTTP2_HEADERS && frame->hd.type != NGHTTP2_DATA) ||
        !(frame->hd.flags & NGHTTP2_FLAG_END_STREAM))
        return 0;
    h2_stream *st = nghttp2_session_get_stream_user_data(session, frame->hd.stream_id);
    if (!st || h2_special(h, frame->hd.stream_id, st)) return 0;

    h2_job *job = calloc(1, sizeof *job);
    job->h2 = h;
    job->stream_id = frame->hd.stream_id;
    memcpy(job->method, st->method, sizeof job->method);
    memcpy(job->path, st->path, sizeof job->path);
    job->headers = st->headers;
    job->body = st->body;
    job->body_len = st->body_len;
    st->headers = st->body = NULL;
    pthread_mutex_lock(&h->lock);
    h->workers++;
    pthread_mutex_unlock(&h->lock);
    pthread_t t;
    if (pthread_create(&t, NULL, h2_worker, job) != 0) {
        pthread_mutex_lock(&h->lock);
        h->workers--;
        pthread_mutex_unlock(&h->lock);
        h2_job_free(job);
        return nghttp2_submit_rst_stream(session, NGHTTP2_FLAG_NONE, frame->hd.stream_id, NGHTTP2_INTERNAL_ERROR);
    }
    pthread_detach(t);
    return 0;
}

static int h2_close(nghttp2_session *session, int32_t stream_id, uint32_t error, void *user) {
    (void)error, (void)user;
    h2_stream *st = nghttp2_session_get_stream_user_data(session, stream_id);
    if (st) {
        nghttp2_session_set_stream_user_data(session, stream_id, NULL);
        h2_stream_free(st);
    }
    return 0;
}

/* Sends the responses of finished workers; streams closed meanwhile are skipped. */
static void h2_flush_jobs(h2_conn *h) {
    char drain[64];
    while (read(h->wake[0], drain, sizeof drain) > 0) {}
    pthread_mutex_lock(&h->lock);
    h2_job *job = h->done;
    h->done = NULL;
    pthread_mutex_unlock(&h->lock);
    while (job) {
        h2_job *next = job->next;
        h2_stream *st = nghttp2_session_get_stream_user_data(h->session, job->stream_id);
        if (st) h2_respond(h->session, job->stream_id, st, job->out ? job->out : "", job->out_len);
        h2_job_free(job);
        job = next;
    }
}

/* Serves one HTTP/2 connection until the peer closes it. */
static void serve_h2(conn *c) {
    h2_conn h = {.c = c};
    if (pipe(h.wake) != 0) return;
    for (int i = 0; i < 2; i++) fcntl(h.wake[i], F_SETFL, O_NONBLOCK);
    pthread_mutex_init(&h.lock, NULL);
    pthread_cond_init(&h.idle, NULL);

    nghttp2_session_callbacks *cb;
    nghttp2_session_callbacks_new(&cb);
    nghttp2_session_callbacks_set_send_callback2(cb, h2_send);
    nghttp2_session_callbacks_set_on_begin_headers_callback(cb, h2_begin_headers);
    nghttp2_session_callbacks_set_on_header_callback(cb, h2_header);
    nghttp2_session_callbacks_set_on_data_chunk_recv_callback(cb, h2_data);
    nghttp2_session_callbacks_set_on_frame_recv_callback(cb, h2_frame);
    nghttp2_session_callbacks_set_on_stream_close_callback(cb, h2_close);
    nghttp2_session_server_new(&h.session, cb, &h);
    nghttp2_session_callbacks_del(cb);

    nghttp2_settings_entry settings = {NGHTTP2_SETTINGS_MAX_CONCURRENT_STREAMS, 100};
    nghttp2_submit_settings(h.session, NGHTTP2_FLAG_NONE, &settings, 1);
    uint8_t buf[16384];
    while (nghttp2_session_send(h.session) == 0 &&
           (nghttp2_session_want_read(h.session) || nghttp2_session_want_write(h.session))) {
        if (!SSL_pending(c->ssl)) { /* TLS may already hold decrypted bytes that poll cannot see */
            struct pollfd p[2] = {{.fd = c->fd, .events = POLLIN}, {.fd = h.wake[0], .events = POLLIN}};
            if (poll(p, 2, -1) < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (p[1].revents & POLLIN) {
                h2_flush_jobs(&h);
                continue;
            }
        }
        long n = conn_read(c, buf, sizeof buf);
        if (n <= 0 || nghttp2_session_mem_recv2(h.session, buf, (size_t)n) < 0) break;
    }

    pthread_mutex_lock(&h.lock);
    while (h.workers) pthread_cond_wait(&h.idle, &h.lock);
    pthread_mutex_unlock(&h.lock);
    for (h2_job *job = h.done, *next; job; job = next) {
        next = job->next;
        h2_job_free(job);
    }
    nghttp2_session_del(h.session);
    close(h.wake[0]);
    close(h.wake[1]);
    pthread_mutex_destroy(&h.lock);
    pthread_cond_destroy(&h.idle);
}

/* ---- HTTP/3 --------------------------------------------------------------- */

/* HTTP/3 over QUIC (ngtcp2 + nghttp3, TLS through OpenSSL's QUIC API) on a UDP
 * socket with the same port number as the TCP listener. One thread runs every
 * QUIC connection; like HTTP/2, each request is handled by handle() on a worker
 * thread and its HTTP/1.1 response is sent as HTTP/3 headers and data once it
 * is ready, so the streams of a connection are served concurrently.
 *
 * Routes only for HTTP/3, answered on the QUIC thread:
 *   /h3/reset         resets the stream (H3_INTERNAL_ERROR), no response
 *   /h3/close         closes the whole connection at once (CONNECTION_CLOSE), no response
 *
 * With blackhole, the UDP socket reads and drops every packet, like a network
 * that blocks QUIC. */

#if TS_HTTP3

#define H3_SCID_LEN 18
#define H3_MAX_UDP 1452            /* bytes in a UDP datagram we send */

typedef struct h3_stream {
    struct h3_stream *next;
    int64_t id;
    char method[16], path[512];
    char *headers, *body, *out;    /* request header lines, request body, response body */
    size_t headers_len, headers_cap, body_len, body_cap, out_len, out_cap;
} h3_stream;

typedef struct h3_conn {
    struct h3_conn *next;
    uint64_t serial;               /* names the connection for the workers; never reused */
    ts_server *server;
    ngtcp2_conn *quic;
    nghttp3_conn *http;
    SSL *ssl;
    ngtcp2_crypto_ossl_ctx *ossl;
    ngtcp2_crypto_conn_ref ref;
    ngtcp2_cid client_dcid;        /* the client's first destination id, until it uses ours */
    struct sockaddr_storage remote;
    socklen_t remote_len;
    h3_stream *streams;
    bool close;                    /* send CONNECTION_CLOSE and drop it */
    bool dead;                     /* drop it */
} h3_conn;

/* A stream's request, handled by a worker thread. */
typedef struct h3_job {
    struct h3_job *next;
    uint64_t serial;
    int64_t stream_id;
    char method[16], path[512];
    char *headers, *body, *out;
    size_t body_len, out_len;
    ts_server *server;
} h3_job;

static ngtcp2_tstamp h3_now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (ngtcp2_tstamp)ts.tv_sec * NGTCP2_SECONDS + (ngtcp2_tstamp)ts.tv_nsec;
}

static void h3_random(uint8_t *dest, size_t len) {
    if (RAND_bytes(dest, (int)len) != 1) abort();
}

static void h3_stream_free(h3_stream *st) {
    free(st->headers);
    free(st->body);
    free(st->out);
    free(st);
}

static h3_stream *h3_find(h3_conn *h, int64_t id) {
    for (h3_stream *st = h->streams; st; st = st->next)
        if (st->id == id) return st;
    return NULL;
}

/* ngtcp2 callbacks */

static void h3_rand_cb(uint8_t *dest, size_t len, const ngtcp2_rand_ctx *ctx) {
    (void)ctx;
    h3_random(dest, len);
}

static int h3_new_cid(ngtcp2_conn *quic, ngtcp2_cid *cid, ngtcp2_stateless_reset_token *token, size_t len,
                      void *user) {
    (void)quic, (void)user;
    h3_random(cid->data, len);
    cid->datalen = len;
    h3_random(token->data, sizeof token->data);
    return 0;
}

static int h3_setup_http(h3_conn *h);

static int h3_recv_tx_key(ngtcp2_conn *quic, ngtcp2_encryption_level level, void *user) {
    (void)quic;
    if (level != NGTCP2_ENCRYPTION_LEVEL_1RTT) return 0;
    h3_conn *h = user;
    if (SSL_session_reused(h->ssl)) atomic_fetch_add(&h->server->h3_resumed, 1);
    return h3_setup_http(h) != 0 ? NGTCP2_ERR_CALLBACK_FAILURE : 0;
}

static int h3_recv_stream_data(ngtcp2_conn *quic, uint32_t flags, int64_t stream_id, uint64_t offset,
                               const uint8_t *data, size_t len, void *user, void *stream_user) {
    (void)offset, (void)stream_user;
    h3_conn *h = user;
    if (!h->http) return 0;
    nghttp3_ssize n = nghttp3_conn_read_stream2(h->http, stream_id, data, len, flags & NGTCP2_STREAM_DATA_FLAG_FIN,
                                                h3_now());
    if (n < 0) return NGTCP2_ERR_CALLBACK_FAILURE;
    ngtcp2_conn_extend_max_stream_offset(quic, stream_id, (uint64_t)n);
    ngtcp2_conn_extend_max_offset(quic, (uint64_t)n);
    return 0;
}

static int h3_acked(ngtcp2_conn *quic, int64_t stream_id, uint64_t offset, uint64_t len, void *user,
                    void *stream_user) {
    (void)quic, (void)offset, (void)stream_user;
    h3_conn *h = user;
    return h->http && nghttp3_conn_add_ack_offset(h->http, stream_id, len) != 0 ? NGTCP2_ERR_CALLBACK_FAILURE : 0;
}

static int h3_stream_close(ngtcp2_conn *quic, uint32_t flags, int64_t stream_id, uint64_t rx_code,
                           uint64_t tx_code, void *user, void *stream_user) {
    (void)quic, (void)stream_user;
    h3_conn *h = user;
    if (!h->http) return 0;
    uint32_t f = NGHTTP3_STREAM_CLOSE_FLAG_NONE;
    if (flags & NGTCP2_STREAM_CLOSE2_FLAG_RX_APP_ERROR_CODE_SET) f |= NGHTTP3_STREAM_CLOSE_FLAG_RX_APP_ERROR_CODE_SET;
    if (flags & NGTCP2_STREAM_CLOSE2_FLAG_TX_APP_ERROR_CODE_SET) f |= NGHTTP3_STREAM_CLOSE_FLAG_TX_APP_ERROR_CODE_SET;
    int rv = nghttp3_conn_close_stream2(h->http, f, stream_id, rx_code, tx_code);
    return rv && rv != NGHTTP3_ERR_STREAM_NOT_FOUND ? NGTCP2_ERR_CALLBACK_FAILURE : 0;
}

static int h3_stream_reset(ngtcp2_conn *quic, int64_t stream_id, uint64_t final_size, uint64_t code, void *user,
                           void *stream_user) {
    (void)quic, (void)final_size, (void)code, (void)stream_user;
    h3_conn *h = user;
    return h->http && nghttp3_conn_shutdown_stream_read(h->http, stream_id) != 0 ? NGTCP2_ERR_CALLBACK_FAILURE : 0;
}

static int h3_stop_sending(ngtcp2_conn *quic, int64_t stream_id, uint64_t code, void *user, void *stream_user) {
    return h3_stream_reset(quic, stream_id, 0, code, user, stream_user);
}

static int h3_extend_streams(ngtcp2_conn *quic, uint64_t max_streams, void *user) {
    (void)quic;
    h3_conn *h = user;
    if (h->http) nghttp3_conn_set_max_client_streams_bidi(h->http, max_streams);
    return 0;
}

static int h3_extend_stream_data(ngtcp2_conn *quic, int64_t stream_id, uint64_t max_data, void *user,
                                 void *stream_user) {
    (void)quic, (void)max_data, (void)stream_user;
    h3_conn *h = user;
    return h->http && nghttp3_conn_unblock_stream(h->http, stream_id) != 0 ? NGTCP2_ERR_CALLBACK_FAILURE : 0;
}

/* nghttp3 callbacks */

static void h3_consume(h3_conn *h, int64_t stream_id, size_t n) {
    ngtcp2_conn_extend_max_stream_offset(h->quic, stream_id, n);
    ngtcp2_conn_extend_max_offset(h->quic, n);
}

static int h3_begin_headers(nghttp3_conn *http, int64_t stream_id, void *user, void *stream_user) {
    (void)stream_user;
    h3_conn *h = user;
    h3_stream *st = calloc(1, sizeof *st);
    if (!st) return NGHTTP3_ERR_CALLBACK_FAILURE;
    st->id = stream_id;
    append(&st->headers, &st->headers_len, &st->headers_cap, "", 0);
    st->next = h->streams;
    h->streams = st;
    nghttp3_conn_set_stream_user_data(http, stream_id, st);
    return 0;
}

static int h3_header(nghttp3_conn *http, int64_t stream_id, int32_t token, nghttp3_rcbuf *name,
                     nghttp3_rcbuf *value, uint8_t flags, void *user, void *stream_user) {
    (void)http, (void)stream_id, (void)flags, (void)user;
    h3_stream *st = stream_user;
    if (!st) return 0;
    nghttp3_vec n = nghttp3_rcbuf_get_buf(name), v = nghttp3_rcbuf_get_buf(value);
    if (token == NGHTTP3_QPACK_TOKEN__METHOD) {
        snprintf(st->method, sizeof st->method, "%.*s", (int)v.len, v.base);
    } else if (token == NGHTTP3_QPACK_TOKEN__PATH) {
        snprintf(st->path, sizeof st->path, "%.*s", (int)v.len, v.base);
    } else if (n.len && n.base[0] != ':') {
        append(&st->headers, &st->headers_len, &st->headers_cap, n.base, n.len);
        append(&st->headers, &st->headers_len, &st->headers_cap, ": ", 2);
        append(&st->headers, &st->headers_len, &st->headers_cap, v.base, v.len);
        append(&st->headers, &st->headers_len, &st->headers_cap, "\r\n", 2);
    }
    return 0;
}

static int h3_recv_data(nghttp3_conn *http, int64_t stream_id, const uint8_t *data, size_t len, void *user,
                        void *stream_user) {
    (void)http;
    h3_stream *st = stream_user;
    if (st) append(&st->body, &st->body_len, &st->body_cap, data, len);
    h3_consume(user, stream_id, len);
    return 0;
}

static int h3_deferred_consume(nghttp3_conn *http, int64_t stream_id, size_t n, void *user, void *stream_user) {
    (void)http, (void)stream_user;
    h3_consume(user, stream_id, n);
    return 0;
}

static nghttp3_ssize h3_read_body(nghttp3_conn *http, int64_t stream_id, nghttp3_vec *vec, size_t veccnt,
                                  uint32_t *flags, void *user, void *stream_user) {
    (void)http, (void)stream_id, (void)veccnt, (void)user;
    h3_stream *st = stream_user;
    vec[0].base = (uint8_t *)st->out;
    vec[0].len = st->out_len;
    *flags |= NGHTTP3_DATA_FLAG_EOF;
    return 1;
}

/* Sends the captured HTTP/1.1 response as HTTP/3. */
static void h3_respond(h3_conn *h, h3_stream *st, const char *raw, size_t raw_len) {
    split_response r;
    if (!split_raw_response(raw, raw_len, &r, &st->out, &st->out_len, &st->out_cap)) {
        ngtcp2_conn_shutdown_stream(h->quic, 0, st->id, NGHTTP3_H3_INTERNAL_ERROR);
        return;
    }
    nghttp3_nv nva[33];
    nva[0] = (nghttp3_nv){(uint8_t *)":status", (uint8_t *)r.status_text, 7, strlen(r.status_text),
                          NGHTTP3_NV_FLAG_NONE};
    for (size_t i = 0; i < r.count; i++)
        nva[i + 1] = (nghttp3_nv){(uint8_t *)r.names[i], (uint8_t *)r.values[i], strlen(r.names[i]),
                                  r.value_lens[i], NGHTTP3_NV_FLAG_NONE};
    nghttp3_data_reader reader = {.read_data = h3_read_body};
    if (nghttp3_conn_submit_response(h->http, st->id, nva, r.count + 1, st->out_len ? &reader : NULL) != 0)
        ngtcp2_conn_shutdown_stream(h->quic, 0, st->id, NGHTTP3_H3_INTERNAL_ERROR);
}

static void *h3_worker(void *arg) {
    h3_job *job = arg;
    ts_server *s = job->server;
    conn capture = {.server = s, .capture = true};
    handle(&capture, job->method, job->path, job->headers, job->body ? job->body : "", job->body_len);
    job->out = capture.out;
    job->out_len = capture.out_len;
    pthread_mutex_lock(&s->lock);
    job->next = s->h3_done;
    s->h3_done = job;
    s->h3_workers--;
    (void)!write(s->h3_wake[1], "x", 1);
    pthread_cond_broadcast(&s->idle);
    pthread_mutex_unlock(&s->lock);
    return NULL;
}

static void h3_job_free(h3_job *job) {
    free(job->headers);
    free(job->body);
    free(job->out);
    free(job);
}

/* The request is complete: answer a route of our own, or hand it to a worker. */
static int h3_end_stream(nghttp3_conn *http, int64_t stream_id, void *user, void *stream_user) {
    (void)http;
    h3_conn *h = user;
    h3_stream *st = stream_user;
    if (!st) return 0;
    atomic_fetch_add(&h->server->h3_requests, 1);
    if (!strcmp(st->path, "/h3/reset")) {
        ngtcp2_conn_shutdown_stream(h->quic, 0, stream_id, NGHTTP3_H3_INTERNAL_ERROR);
        return 0;
    }
    if (!strcmp(st->path, "/h3/close")) {
        h->close = true;
        return 0;
    }
    ts_server *s = h->server;
    h3_job *job = calloc(1, sizeof *job);
    if (!job) return NGHTTP3_ERR_CALLBACK_FAILURE;
    job->server = s;
    job->serial = h->serial;
    job->stream_id = stream_id;
    memcpy(job->method, st->method, sizeof job->method);
    memcpy(job->path, st->path, sizeof job->path);
    job->headers = st->headers;
    job->body = st->body;
    job->body_len = st->body_len;
    st->headers = st->body = NULL;
    pthread_mutex_lock(&s->lock);
    s->h3_workers++;
    pthread_mutex_unlock(&s->lock);
    pthread_t t;
    if (pthread_create(&t, NULL, h3_worker, job) != 0) {
        pthread_mutex_lock(&s->lock);
        s->h3_workers--;
        pthread_mutex_unlock(&s->lock);
        h3_job_free(job);
        ngtcp2_conn_shutdown_stream(h->quic, 0, stream_id, NGHTTP3_H3_INTERNAL_ERROR);
        return 0;
    }
    pthread_detach(t);
    return 0;
}

static int h3_http_stream_close(nghttp3_conn *http, int64_t stream_id, uint64_t code, void *user,
                                void *stream_user) {
    (void)http, (void)code;
    h3_conn *h = user;
    if (!stream_user) return 0;
    for (h3_stream **p = &h->streams; *p; p = &(*p)->next) {
        if ((*p)->id == stream_id) {
            h3_stream *st = *p;
            *p = st->next;
            h3_stream_free(st);
            break;
        }
    }
    return 0;
}

static int h3_http_stop_sending(nghttp3_conn *http, int64_t stream_id, uint64_t code, void *user,
                                void *stream_user) {
    (void)http, (void)stream_user;
    h3_conn *h = user;
    return ngtcp2_conn_shutdown_stream_read(h->quic, 0, stream_id, code) ? NGHTTP3_ERR_CALLBACK_FAILURE : 0;
}

static int h3_http_reset_stream(nghttp3_conn *http, int64_t stream_id, uint64_t code, void *user,
                                void *stream_user) {
    (void)http, (void)stream_user;
    h3_conn *h = user;
    return ngtcp2_conn_shutdown_stream_write(h->quic, 0, stream_id, code) ? NGHTTP3_ERR_CALLBACK_FAILURE : 0;
}

static void h3_http_rand(uint8_t *dest, size_t len) { h3_random(dest, len); }

/* HTTP/3 needs three unidirectional streams of its own: control and QPACK. */
static int h3_setup_http(h3_conn *h) {
    if (h->http) return 0;
    if (ngtcp2_conn_get_streams_uni_left(h->quic) < 3) return -1;
    static const nghttp3_callbacks callbacks = {
        .acked_stream_data = NULL,
        .stream_close = h3_http_stream_close,
        .recv_data = h3_recv_data,
        .deferred_consume = h3_deferred_consume,
        .begin_headers = h3_begin_headers,
        .recv_header = h3_header,
        .stop_sending = h3_http_stop_sending,
        .end_stream = h3_end_stream,
        .reset_stream = h3_http_reset_stream,
        .rand = h3_http_rand,
    };
    nghttp3_settings settings;
    nghttp3_settings_default(&settings);
    if (nghttp3_conn_server_new(&h->http, &callbacks, &settings, nghttp3_mem_default(), h) != 0) return -1;
    const ngtcp2_transport_params *params = ngtcp2_conn_get_local_transport_params(h->quic);
    nghttp3_conn_set_max_client_streams_bidi(h->http, params->initial_max_streams_bidi);
    int64_t control, encoder, decoder;
    if (ngtcp2_conn_open_uni_stream(h->quic, &control, NULL) || nghttp3_conn_bind_control_stream(h->http, control) ||
        ngtcp2_conn_open_uni_stream(h->quic, &encoder, NULL) || ngtcp2_conn_open_uni_stream(h->quic, &decoder, NULL) ||
        nghttp3_conn_bind_qpack_streams(h->http, encoder, decoder))
        return -1;
    return 0;
}

/* connections */

static ngtcp2_conn *h3_get_conn(ngtcp2_crypto_conn_ref *ref) { return ((h3_conn *)ref->user_data)->quic; }

static int h3_select_alpn(SSL *ssl, const unsigned char **out, unsigned char *out_len, const unsigned char *in,
                          unsigned int in_len, void *arg) {
    (void)ssl, (void)arg;
    static const unsigned char protocols[] = "\x02h3";
    unsigned char *selected = NULL;
    if (SSL_select_next_proto(&selected, out_len, protocols, sizeof protocols - 1, in, in_len) !=
        OPENSSL_NPN_NEGOTIATED)
        return SSL_TLSEXT_ERR_ALERT_FATAL;
    *out = selected;
    return SSL_TLSEXT_ERR_OK;
}

static void h3_conn_free(h3_conn *h) {
    while (h->streams) {
        h3_stream *st = h->streams;
        h->streams = st->next;
        h3_stream_free(st);
    }
    nghttp3_conn_del(h->http);
    ngtcp2_conn_del(h->quic);
    SSL_free(h->ssl);
    ngtcp2_crypto_ossl_ctx_del(h->ossl);
    free(h);
}

static void h3_send(ts_server *s, h3_conn *h, const uint8_t *data, size_t len) {
    (void)!sendto(s->udp_fd, data, len, 0, (struct sockaddr *)&h->remote, h->remote_len);
}

/* Sends what ngtcp2 and nghttp3 have queued. Returns false when the connection must go. */
static bool h3_flush(ts_server *s, h3_conn *h) {
    uint8_t buf[H3_MAX_UDP];
    ngtcp2_path_storage ps;
    ngtcp2_path_storage_zero(&ps);
    ngtcp2_pkt_info pi;
    ngtcp2_tstamp ts = h3_now();
    for (;;) {
        int64_t stream_id = -1;
        int fin = 0;
        nghttp3_vec vec[16];
        nghttp3_ssize count = 0;
        if (h->http && ngtcp2_conn_get_max_data_left(h->quic)) {
            count = nghttp3_conn_writev_stream(h->http, &stream_id, &fin, vec, 16);
            if (count < 0) return false;
        }
        ngtcp2_ssize written = 0;
        uint32_t flags = NGTCP2_WRITE_STREAM_FLAG_MORE | (fin ? NGTCP2_WRITE_STREAM_FLAG_FIN : 0);
        ngtcp2_ssize n = ngtcp2_conn_writev_stream(h->quic, &ps.path, &pi, buf, sizeof buf, &written, flags,
                                                   stream_id, (const ngtcp2_vec *)vec, (size_t)count, ts);
        if (n < 0) {
            if (n == NGTCP2_ERR_STREAM_DATA_BLOCKED) {
                nghttp3_conn_block_stream(h->http, stream_id);
                continue;
            }
            if (n == NGTCP2_ERR_STREAM_SHUT_WR) {
                nghttp3_conn_shutdown_stream_write(h->http, stream_id);
                continue;
            }
            if (n == NGTCP2_ERR_WRITE_MORE) {
                if (nghttp3_conn_add_write_offset(h->http, stream_id, (size_t)written)) return false;
                continue;
            }
            return false;
        }
        if (written >= 0 && h->http && nghttp3_conn_add_write_offset(h->http, stream_id, (size_t)written))
            return false;
        if (n == 0) break;
        h3_send(s, h, buf, (size_t)n);
    }
    ngtcp2_conn_update_pkt_tx_time(h->quic, ts);
    return true;
}

/* Sends CONNECTION_CLOSE (an HTTP/3 application close with NO_ERROR) and marks the connection dead. */
static void h3_close(ts_server *s, h3_conn *h) {
    h->dead = true;
    if (ngtcp2_conn_in_closing_period(h->quic) || ngtcp2_conn_in_draining_period(h->quic)) return;
    uint8_t buf[H3_MAX_UDP];
    ngtcp2_path_storage ps;
    ngtcp2_path_storage_zero(&ps);
    ngtcp2_pkt_info pi;
    ngtcp2_ccerr err;
    ngtcp2_ccerr_default(&err);
    ngtcp2_ccerr_set_application_error(&err, NGHTTP3_H3_NO_ERROR, NULL, 0);
    ngtcp2_ssize n = ngtcp2_conn_write_connection_close(h->quic, &ps.path, &pi, buf, sizeof buf, &err, h3_now());
    if (n > 0) {
        h3_send(s, h, buf, (size_t)n);
        atomic_fetch_add(&s->h3_closed, 1);
    }
}

static h3_conn *h3_lookup(ts_server *s, const uint8_t *dcid, size_t dcid_len) {
    for (h3_conn *h = s->h3_conns; h; h = h->next) {
        if (h->client_dcid.datalen == dcid_len && !memcmp(h->client_dcid.data, dcid, dcid_len)) return h;
        ngtcp2_cid ids[16];
        size_t n = ngtcp2_conn_get_scid(h->quic, NULL);
        if (n > 16) continue;
        ngtcp2_conn_get_scid(h->quic, ids);
        for (size_t i = 0; i < n; i++)
            if (ids[i].datalen == dcid_len && !memcmp(ids[i].data, dcid, dcid_len)) return h;
    }
    return NULL;
}

/* A new connection from a client's Initial packet. */
static h3_conn *h3_accept(ts_server *s, const uint8_t *data, size_t len, const struct sockaddr_storage *remote,
                          socklen_t remote_len) {
    ngtcp2_pkt_hd hd;
    if (ngtcp2_accept(&hd, data, len) != 0) return NULL;
    h3_conn *h = calloc(1, sizeof *h);
    if (!h) return NULL;
    h->server = s;
    h->serial = ++s->h3_serial;
    h->remote = *remote;
    h->remote_len = remote_len;
    h->client_dcid = hd.dcid;
    h->ref = (ngtcp2_crypto_conn_ref){.get_conn = h3_get_conn, .user_data = h};

    static const ngtcp2_callbacks callbacks = {
        .recv_client_initial = ngtcp2_crypto_recv_client_initial_cb,
        .recv_crypto_data = ngtcp2_crypto_recv_crypto_data_cb,
        .encrypt = ngtcp2_crypto_encrypt_cb,
        .decrypt = ngtcp2_crypto_decrypt_cb,
        .hp_mask = ngtcp2_crypto_hp_mask_cb,
        .recv_stream_data = h3_recv_stream_data,
        .acked_stream_data_offset = h3_acked,
        .rand = h3_rand_cb,
        .update_key = ngtcp2_crypto_update_key_cb,
        .stream_reset = h3_stream_reset,
        .extend_max_remote_streams_bidi = h3_extend_streams,
        .extend_max_stream_data = h3_extend_stream_data,
        .delete_crypto_aead_ctx = ngtcp2_crypto_delete_crypto_aead_ctx_cb,
        .delete_crypto_cipher_ctx = ngtcp2_crypto_delete_crypto_cipher_ctx_cb,
        .stream_stop_sending = h3_stop_sending,
        .version_negotiation = ngtcp2_crypto_version_negotiation_cb,
        .recv_tx_key = h3_recv_tx_key,
        .get_new_connection_id2 = h3_new_cid,
        .get_path_challenge_data2 = ngtcp2_crypto_get_path_challenge_data2_cb,
        .stream_close2 = h3_stream_close,
    };
    ngtcp2_settings settings;
    ngtcp2_settings_default(&settings);
    settings.initial_ts = h3_now();
    settings.max_tx_udp_payload_size = H3_MAX_UDP;
    ngtcp2_transport_params params;
    ngtcp2_transport_params_default(&params);
    /* small windows, so that large transfers need flow control updates */
    params.initial_max_stream_data_bidi_local = 256 << 10;
    params.initial_max_stream_data_bidi_remote = 256 << 10;
    params.initial_max_stream_data_uni = 256 << 10;
    params.initial_max_data = 1 << 20;
    params.initial_max_streams_bidi = 100;
    params.initial_max_streams_uni = 3;
    params.max_idle_timeout = 30 * NGTCP2_SECONDS;
    params.active_connection_id_limit = 7;
    params.original_dcid = hd.dcid;
    params.original_dcid_present = 1;

    ngtcp2_cid scid = {.datalen = H3_SCID_LEN};
    h3_random(scid.data, scid.datalen);
    ngtcp2_path path = {
        .local = {.addr = (ngtcp2_sockaddr *)&s->udp_addr, .addrlen = s->udp_addr_len},
        .remote = {.addr = (ngtcp2_sockaddr *)&h->remote, .addrlen = h->remote_len},
    };
    if (ngtcp2_conn_server_new(&h->quic, &hd.scid, &scid, &path, hd.version, &callbacks, &settings, &params, NULL,
                               h) != 0 ||
        ngtcp2_crypto_ossl_ctx_new(&h->ossl, NULL) != 0 || !(h->ssl = SSL_new(s->h3_tls))) {
        h3_conn_free(h);
        return NULL;
    }
    ngtcp2_crypto_ossl_ctx_set_ssl(h->ossl, h->ssl);
    if (ngtcp2_crypto_ossl_configure_server_session(h->ssl) != 0) {
        h3_conn_free(h);
        return NULL;
    }
    SSL_set_app_data(h->ssl, &h->ref);
    SSL_set_accept_state(h->ssl);
    ngtcp2_conn_set_tls_native_handle(h->quic, h->ossl);
    h->next = s->h3_conns;
    s->h3_conns = h;
    atomic_fetch_add(&s->h3_accepted, 1);
    return h;
}

static void h3_read_packet(ts_server *s, const uint8_t *data, size_t len, const struct sockaddr_storage *remote,
                           socklen_t remote_len) {
    ngtcp2_version_cid vc;
    if (ngtcp2_pkt_decode_version_cid(&vc, data, len, H3_SCID_LEN) != 0) return; /* version negotiation: v1 only */
    h3_conn *h = h3_lookup(s, vc.dcid, vc.dcidlen);
    if (!h && !(h = h3_accept(s, data, len, remote, remote_len))) return;
    if (h->dead) return;
    ngtcp2_path path = {
        .local = {.addr = (ngtcp2_sockaddr *)&s->udp_addr, .addrlen = s->udp_addr_len},
        .remote = {.addr = (ngtcp2_sockaddr *)remote, .addrlen = remote_len},
    };
    ngtcp2_pkt_info pi = {0};
    int rv = ngtcp2_conn_read_pkt(h->quic, &path, &pi, data, len, h3_now());
    if (rv == NGTCP2_ERR_DRAINING || rv == NGTCP2_ERR_DROP_CONN) h->dead = true;
    else if (rv != 0) h3_close(s, h);
}

/* Sends the responses of finished workers; streams closed meanwhile are skipped. */
static void h3_flush_jobs(ts_server *s) {
    char drain[64];
    while (read(s->h3_wake[0], drain, sizeof drain) > 0) {}
    pthread_mutex_lock(&s->lock);
    h3_job *job = s->h3_done;
    s->h3_done = NULL;
    pthread_mutex_unlock(&s->lock);
    while (job) {
        h3_job *next = job->next;
        for (h3_conn *h = s->h3_conns; h; h = h->next) {
            h3_stream *st = h->serial == job->serial && !h->dead ? h3_find(h, job->stream_id) : NULL;
            if (st) h3_respond(h, st, job->out ? job->out : "", job->out_len);
        }
        h3_job_free(job);
        job = next;
    }
}

static void *h3_main(void *arg) {
    ts_server *s = arg;
    uint8_t buf[65536];
    while (!atomic_load(&s->stopping)) {
        /* timers, pending writes and closes of every connection */
        ngtcp2_tstamp now = h3_now(), next = now + NGTCP2_SECONDS;
        if (atomic_exchange(&s->h3_close_all, false))
            for (h3_conn *h = s->h3_conns; h; h = h->next) h->close = true;
        for (h3_conn **p = &s->h3_conns; *p;) {
            h3_conn *h = *p;
            if (!h->dead && ngtcp2_conn_get_expiry(h->quic) <= now && ngtcp2_conn_handle_expiry(h->quic, now) != 0)
                h->dead = true;
            if (!h->dead && h->close) h3_close(s, h);
            if (!h->dead && !h3_flush(s, h)) h3_close(s, h);
            if (h->dead) {
                *p = h->next;
                h3_conn_free(h);
                continue;
            }
            ngtcp2_tstamp expiry = ngtcp2_conn_get_expiry(h->quic);
            if (expiry < next) next = expiry;
            p = &h->next;
        }
        /* ts_server_h3_refuse_after: from now on the kernel answers with ICMP port unreachable */
        uint64_t refuse_at = atomic_load(&s->h3_refuse_at);
        if (refuse_at && s->udp_fd >= 0) {
            if (refuse_at <= now) {
                close(s->udp_fd);
                s->udp_fd = -1;
            } else if (refuse_at < next) {
                next = refuse_at;
            }
        }
        int timeout = next <= now ? 0 : (int)((next - now) / NGTCP2_MILLISECONDS) + 1;
        struct pollfd p[2] = {{.fd = s->udp_fd, .events = POLLIN}, {.fd = s->h3_wake[0], .events = POLLIN}};
        if (poll(p, 2, timeout) < 0 && errno != EINTR) break;
        if (p[1].revents & POLLIN) h3_flush_jobs(s);
        if (!(p[0].revents & POLLIN)) continue;
        for (;;) { /* everything that arrived */
            struct sockaddr_storage remote;
            socklen_t remote_len = sizeof remote;
            ssize_t n = recvfrom(s->udp_fd, buf, sizeof buf, MSG_DONTWAIT, (struct sockaddr *)&remote, &remote_len);
            if (n <= 0) break;
            if (!s->h3_blackhole) h3_read_packet(s, buf, (size_t)n, &remote, remote_len);
        }
    }
    while (s->h3_conns) {
        h3_conn *h = s->h3_conns;
        s->h3_conns = h->next;
        h3_conn_free(h);
    }
    return NULL;
}

/* Binds the UDP socket to the TCP listener's port number, on 127.0.0.1 or ::1, and starts
 * the QUIC thread. */
static bool h3_start(ts_server *s, const char *cert_file, const char *key_file, bool blackhole, bool ipv6) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, (void (*)(void))ngtcp2_crypto_ossl_init);
    s->h3_blackhole = blackhole;
    memset(&s->udp_addr, 0, sizeof s->udp_addr);
    if (ipv6) {
        struct sockaddr_in6 *a = (struct sockaddr_in6 *)&s->udp_addr;
        *a = (struct sockaddr_in6){.sin6_family = AF_INET6, .sin6_port = htons(s->port), .sin6_addr = in6addr_loopback};
        s->udp_addr_len = sizeof *a;
    } else {
        struct sockaddr_in *a = (struct sockaddr_in *)&s->udp_addr;
        *a = (struct sockaddr_in){.sin_family = AF_INET, .sin_port = htons(s->port),
                                  .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
        s->udp_addr_len = sizeof *a;
    }
    s->udp_fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_DGRAM, 0);
    if (s->udp_fd < 0 || bind(s->udp_fd, (struct sockaddr *)&s->udp_addr, s->udp_addr_len) != 0) return false;
    s->h3_tls = SSL_CTX_new(TLS_server_method());
    if (!s->h3_tls || SSL_CTX_use_certificate_chain_file(s->h3_tls, cert_file) != 1 ||
        SSL_CTX_use_PrivateKey_file(s->h3_tls, key_file, SSL_FILETYPE_PEM) != 1)
        return false;
    SSL_CTX_set_alpn_select_cb(s->h3_tls, h3_select_alpn, NULL);
    if (pipe(s->h3_wake) != 0) return false;
    for (int i = 0; i < 2; i++) fcntl(s->h3_wake[i], F_SETFL, O_NONBLOCK);
    s->h3 = true;
    pthread_create(&s->h3_thread, NULL, h3_main, s);
    return true;
}

static void h3_stop(ts_server *s) {
    if (s->h3) {
        (void)!write(s->h3_wake[1], "x", 1);
        pthread_join(s->h3_thread, NULL);
        pthread_mutex_lock(&s->lock);
        while (s->h3_workers) pthread_cond_wait(&s->idle, &s->lock);
        pthread_mutex_unlock(&s->lock);
        for (h3_job *job = s->h3_done, *next; job; job = next) {
            next = job->next;
            h3_job_free(job);
        }
        close(s->h3_wake[0]);
        close(s->h3_wake[1]);
    }
    if (s->udp_fd >= 0) close(s->udp_fd);
    if (s->h3_tls) SSL_CTX_free(s->h3_tls);
}

#endif /* TS_HTTP3 */

/* Closes the sending side and reads until the peer closes too (at most 1 s), so
 * a frame the peer sends late (a WINDOW_UPDATE after GOAWAY) does not make the
 * kernel answer with a TCP reset that destroys the response still unread. */
static void linger_close(conn *c) {
    SSL_shutdown(c->ssl);
    shutdown(c->fd, SHUT_WR);
    char drain[4096];
    struct pollfd p = {.fd = c->fd, .events = POLLIN};
    for (int i = 0; i < 20 && !atomic_load(&c->server->stopping) && poll(&p, 1, 50) >= 0; i++) {
        if ((p.revents & POLLIN) && recv(c->fd, drain, sizeof drain, 0) <= 0) break;
    }
}

static void *conn_main(void *arg) {
    conn *c = arg;
    ts_server *s = c->server;
    if (s->tls) {
        c->ssl = SSL_new(s->tls);
        SSL_set_fd(c->ssl, c->fd);
        int delay = atomic_load(&s->tls_delay_ms);
        if (delay) sleep_ms(s, delay);
        if (SSL_accept(c->ssl) == 1) {
            if (SSL_session_reused(c->ssl)) atomic_fetch_add(&s->resumed, 1);
            const unsigned char *alpn = NULL;
            unsigned alpn_len = 0;
            SSL_get0_alpn_selected(c->ssl, &alpn, &alpn_len);
            if (alpn_len == 2 && !memcmp(alpn, "h2", 2)) {
                serve_h2(c);
                linger_close(c);
            } else {
                serve(c);
            }
        }
        SSL_shutdown(c->ssl);
        SSL_free(c->ssl);
    } else {
        serve(c);
    }
    pthread_mutex_lock(&s->lock);
    for (int i = 0; i < s->active; i++) {
        if (s->fds[i] == c->fd) {
            s->fds[i] = s->fds[--s->active];
            break;
        }
    }
    close(c->fd);
    pthread_cond_broadcast(&s->idle);
    pthread_mutex_unlock(&s->lock);
    free(c->buf);
    free(c->out);
    free(c);
    return NULL;
}

static void *accept_main(void *arg) {
    ts_server *s = arg;
    while (!atomic_load(&s->stopping)) {
        int fd = accept(s->listen_fd, NULL, NULL);
        if (fd < 0) {
            if (errno == EINTR) continue;
            break;
        }
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
        pthread_mutex_lock(&s->lock);
        if (atomic_load(&s->stopping) || s->active == MAX_CONNS) {
            pthread_mutex_unlock(&s->lock);
            close(fd);
            continue;
        }
        s->fds[s->active++] = fd;
        pthread_mutex_unlock(&s->lock);
        atomic_fetch_add(&s->accepted, 1);

        conn *c = calloc(1, sizeof *c);
        c->server = s;
        c->fd = fd;
        pthread_t t;
        pthread_create(&t, NULL, conn_main, c);
        pthread_detach(t);
    }
    return NULL;
}

/* Picks "h2" when the client offers it, otherwise "http/1.1". */
static int select_alpn(SSL *ssl, const unsigned char **out, unsigned char *out_len, const unsigned char *in,
                       unsigned int in_len, void *arg) {
    (void)ssl, (void)arg;
    static const unsigned char protocols[] = "\x02h2\x08http/1.1";
    unsigned char *selected = NULL;
    if (SSL_select_next_proto(&selected, out_len, protocols, sizeof protocols - 1, in, in_len) !=
        OPENSSL_NPN_NEGOTIATED)
        return SSL_TLSEXT_ERR_NOACK;
    *out = selected;
    return SSL_TLSEXT_ERR_OK;
}

ts_server *ts_server_start(const char *cert_file, const char *key_file) {
    return ts_server_start_http2(cert_file, key_file, false);
}

static ts_server *server_start(const char *cert_file, const char *key_file, bool http2) {
    ts_server *s = calloc(1, sizeof *s);
    s->udp_fd = -1;
    pthread_mutex_init(&s->lock, NULL);
    pthread_cond_init(&s->idle, NULL);
    pthread_cond_init(&s->barrier, NULL);

    if (cert_file && key_file) {
        s->tls = SSL_CTX_new(TLS_server_method());
        if (SSL_CTX_use_certificate_chain_file(s->tls, cert_file) != 1 ||
            SSL_CTX_use_PrivateKey_file(s->tls, key_file, SSL_FILETYPE_PEM) != 1) {
            ERR_print_errors_fp(stderr);
            SSL_CTX_free(s->tls);
            free(s);
            return NULL;
        }
        if (http2) SSL_CTX_set_alpn_select_cb(s->tls, select_alpn, NULL);
    }

    s->listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    int one = 1;
    setsockopt(s->listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_port = 0, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t addr_len = sizeof addr;
    if (bind(s->listen_fd, (struct sockaddr *)&addr, sizeof addr) != 0 || listen(s->listen_fd, 64) != 0 ||
        getsockname(s->listen_fd, (struct sockaddr *)&addr, &addr_len) != 0) {
        close(s->listen_fd);
        if (s->tls) SSL_CTX_free(s->tls);
        free(s);
        return NULL;
    }
    s->port = ntohs(addr.sin_port);
    pthread_create(&s->acceptor, NULL, accept_main, s);
    return s;
}

ts_server *ts_server_start_http2(const char *cert_file, const char *key_file, bool http2) {
    return server_start(cert_file, key_file, http2);
}

ts_server *ts_server_start_http3(const char *cert_file, const char *key_file, bool blackhole, bool ipv6) {
#if TS_HTTP3
    if (!cert_file || !key_file) return NULL;
    /* the UDP port must have the TCP port's number: try a few until both are free */
    for (int attempt = 0; attempt < 20; attempt++) {
        ts_server *s = server_start(cert_file, key_file, true);
        if (!s) return NULL;
        if (h3_start(s, cert_file, key_file, blackhole, ipv6)) return s;
        ts_server_stop(s);
    }
#else
    (void)cert_file, (void)key_file, (void)blackhole, (void)ipv6;
#endif
    return NULL;
}

bool ts_server_http3_supported(void) { return TS_HTTP3; }

void ts_server_h3_refuse_after(ts_server *s, int ms) {
#if TS_HTTP3
    atomic_store(&s->h3_refuse_at, h3_now() + (uint64_t)ms * NGTCP2_MILLISECONDS);
    (void)!write(s->h3_wake[1], "x", 1);
#else
    (void)s, (void)ms;
#endif
}

void ts_server_set_tls_delay(ts_server *s, int ms) { atomic_store(&s->tls_delay_ms, ms); }

void ts_server_set_max_tls(ts_server *s, bool tls12) {
    SSL_CTX_set_max_proto_version(s->tls, tls12 ? TLS1_2_VERSION : 0);
}

void ts_server_h3_close_connections(ts_server *s) {
#if TS_HTTP3
    atomic_store(&s->h3_close_all, true);
    if (s->h3) (void)!write(s->h3_wake[1], "x", 1);
#else
    (void)s;
#endif
}

uint32_t ts_server_h3_requests(const ts_server *s) {
#if TS_HTTP3
    return atomic_load(&((ts_server *)s)->h3_requests);
#else
    (void)s;
    return 0;
#endif
}

uint32_t ts_server_h3_closed(const ts_server *s) {
#if TS_HTTP3
    return atomic_load(&((ts_server *)s)->h3_closed);
#else
    (void)s;
    return 0;
#endif
}

uint32_t ts_server_h3_resumed(const ts_server *s) {
#if TS_HTTP3
    return atomic_load(&((ts_server *)s)->h3_resumed);
#else
    (void)s;
    return 0;
#endif
}

uint32_t ts_server_h3_connections(const ts_server *s) {
#if TS_HTTP3
    return atomic_load(&((ts_server *)s)->h3_accepted);
#else
    (void)s;
    return 0;
#endif
}

uint16_t ts_server_port(const ts_server *s) { return s->port; }

uint32_t ts_server_connections(const ts_server *s) { return atomic_load(&((ts_server *)s)->accepted); }
uint32_t ts_server_resumed_sessions(const ts_server *s) { return atomic_load(&((ts_server *)s)->resumed); }
uint32_t ts_server_ws_pings(const ts_server *s) { return atomic_load(&((ts_server *)s)->ws_pings); }
uint32_t ts_server_ws_pongs(const ts_server *s) { return atomic_load(&((ts_server *)s)->ws_pongs); }
int ts_server_ws_open(const ts_server *s) { return atomic_load(&((ts_server *)s)->ws_open); }
int ts_server_endless_open(const ts_server *s) { return atomic_load(&((ts_server *)s)->endless_open); }
int ts_server_ws_close_code(const ts_server *s) { return atomic_load(&((ts_server *)s)->ws_close_code); }
uint32_t ts_server_hits(const ts_server *s, int key) {
    return key >= 0 && key < 64 ? atomic_load(&((ts_server *)s)->hits[key]) : 0;
}

void ts_server_stop(ts_server *s) {
    if (!s) return;
    atomic_store(&s->stopping, true);
    pthread_mutex_lock(&s->lock);
    pthread_cond_broadcast(&s->barrier);   /* /barrier requests give up */
    pthread_mutex_unlock(&s->lock);
#if TS_HTTP3
    h3_stop(s);
#endif
    shutdown(s->listen_fd, SHUT_RDWR);
    close(s->listen_fd);
    pthread_join(s->acceptor, NULL);
    pthread_mutex_lock(&s->lock);
    for (int i = 0; i < s->active; i++) shutdown(s->fds[i], SHUT_RDWR);
    while (s->active) pthread_cond_wait(&s->idle, &s->lock);
    pthread_mutex_unlock(&s->lock);
    if (s->tls) SSL_CTX_free(s->tls);
    pthread_mutex_destroy(&s->lock);
    pthread_cond_destroy(&s->idle);
    pthread_cond_destroy(&s->barrier);
    free(s);
}
