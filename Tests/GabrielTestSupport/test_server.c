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
    pthread_mutex_t lock;
    pthread_cond_t idle;
    int fds[MAX_CONNS];
    int active;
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
    int arg = 0;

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
    if (!strcmp(path, "/headers-out"))
        return respond(c, 200, "X-Custom: hello\r\nX-Multi: a\r\nX-Multi: b\r\n", "ok", 2, head, false);
    if (sscanf(path, "/status/%d", &arg) == 1) {
        if (arg == 204 || arg == 304) return respond(c, arg, NULL, NULL, 0, true, false);
        char out[64];
        snprintf(out, sizeof out, "status %d", arg);
        return respond_text(c, arg, out, head);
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
    if (sscanf(path, "/delay/%d", &arg) == 1) {
        if (!sleep_ms(c->server, arg)) return false;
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
        size_t ex_len = 0;
        if (header_value(headers, "Expect", &ex_len)) conn_write(c, "HTTP/1.1 100 Continue\r\n\r\n", 25);

        while (c->len < body_len) {
            if (!fill(c)) { free(head); return; }
        }
        char *body = malloc(body_len + 1);
        memcpy(body, c->buf, body_len);
        consume(c, body_len);

        /* keep only the header lines for /headers */
        char *blank = strstr(headers, "\r\n\r\n");
        if (blank) blank[2] = 0;
        if (!strncmp(path, "/ws", 3) && strncmp(path, "/ws-reject", 10)) {
            ws_serve(c, path, headers);
            free(head);
            free(body);
            return;
        }
        bool keep = handle(c, method, path, headers, body, body_len);
        free(head);
        free(body);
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
 *   /h2/big-header/<n>         200 with an X-Big header of n 'a' characters
 */

typedef struct h2_stream {
    char method[16], path[512];
    char *headers, *body, *out;    /* request header lines, request body, response body */
    size_t headers_len, headers_cap, body_len, body_cap, out_len, out_cap, sent;
    size_t reset_at;               /* nonzero: reset the stream after this many body bytes */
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
    (void)session, (void)stream_id, (void)user;
    h2_stream *st = source->ptr;
    size_t end = st->reset_at ? st->reset_at : st->out_len;
    if (st->sent == end && st->reset_at) return NGHTTP2_ERR_TEMPORAL_CALLBACK_FAILURE; /* RST_STREAM INTERNAL_ERROR */
    size_t n = end - st->sent < length ? end - st->sent : length;
    memcpy(buf, st->out + st->sent, n);
    st->sent += n;
    if (st->sent == st->out_len) *flags |= NGHTTP2_DATA_FLAG_EOF;
    return (nghttp2_ssize)n;
}

/* Turns the captured HTTP/1.1 response into an HTTP/2 response. */
static int h2_respond(nghttp2_session *session, int32_t stream_id, h2_stream *st, const char *raw, size_t raw_len) {
    int status = 0;
    const char *end = raw_len ? strstr(raw, "\r\n\r\n") : NULL;
    if (!end || sscanf(raw, "HTTP/1.1 %d", &status) != 1)
        return nghttp2_submit_rst_stream(session, NGHTTP2_FLAG_NONE, stream_id, NGHTTP2_INTERNAL_ERROR);

    char status_text[8], names[32][64];
    snprintf(status_text, sizeof status_text, "%d", status);
    nghttp2_nv nva[33];
    size_t count = 0;
    nva[count++] = (nghttp2_nv){(uint8_t *)":status", (uint8_t *)status_text, 7, strlen(status_text),
                                NGHTTP2_NV_FLAG_NONE};
    bool chunked = false;
    for (const char *line = strstr(raw, "\r\n") + 2; line < end && count < 33;) {
        const char *eol = strstr(line, "\r\n"), *colon = memchr(line, ':', (size_t)(eol - line));
        if (colon && colon - line < 64) {
            size_t nl = (size_t)(colon - line);
            const char *v = colon + 1;
            while (*v == ' ') v++;
            for (size_t i = 0; i < nl; i++) names[count][i] = (char)tolower((unsigned char)line[i]);
            names[count][nl] = 0;
            if (!strcmp(names[count], "transfer-encoding")) chunked = true;
            /* connection-specific headers are not allowed in HTTP/2 */
            if (strcmp(names[count], "connection") && strcmp(names[count], "transfer-encoding") &&
                strcmp(names[count], "keep-alive")) {
                nva[count] = (nghttp2_nv){(uint8_t *)names[count], (uint8_t *)v, nl, (size_t)(eol - v),
                                          NGHTTP2_NV_FLAG_NONE};
                count++;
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
            append(&st->out, &st->out_len, &st->out_cap, data + 2, n);
            body = data + 2 + n + 2;
        }
    } else {
        append(&st->out, &st->out_len, &st->out_cap, body, (size_t)(stop - body));
    }
    nghttp2_data_provider2 provider = {.source.ptr = st, .read_callback = h2_read_body};
    return nghttp2_submit_response2(session, stream_id, nva, count, st->out_len ? &provider : NULL);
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

ts_server *ts_server_start_http2(const char *cert_file, const char *key_file, bool http2) {
    ts_server *s = calloc(1, sizeof *s);
    pthread_mutex_init(&s->lock, NULL);
    pthread_cond_init(&s->idle, NULL);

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

uint16_t ts_server_port(const ts_server *s) { return s->port; }

uint32_t ts_server_connections(const ts_server *s) { return atomic_load(&((ts_server *)s)->accepted); }
uint32_t ts_server_resumed_sessions(const ts_server *s) { return atomic_load(&((ts_server *)s)->resumed); }
uint32_t ts_server_ws_pings(const ts_server *s) { return atomic_load(&((ts_server *)s)->ws_pings); }
uint32_t ts_server_ws_pongs(const ts_server *s) { return atomic_load(&((ts_server *)s)->ws_pongs); }
int ts_server_ws_open(const ts_server *s) { return atomic_load(&((ts_server *)s)->ws_open); }
int ts_server_ws_close_code(const ts_server *s) { return atomic_load(&((ts_server *)s)->ws_close_code); }
uint32_t ts_server_hits(const ts_server *s, int key) {
    return key >= 0 && key < 64 ? atomic_load(&((ts_server *)s)->hits[key]) : 0;
}

void ts_server_stop(ts_server *s) {
    if (!s) return;
    atomic_store(&s->stopping, true);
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
    free(s);
}
