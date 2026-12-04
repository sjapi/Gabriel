#include "test_server.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <openssl/err.h>
#include <openssl/ssl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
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
} conn;

/* ---- I/O ---------------------------------------------------------------- */

static long conn_read(conn *c, void *p, size_t n) {
    if (c->ssl) {
        int r = SSL_read(c->ssl, p, (int)n);
        return r > 0 ? r : -1;
    }
    ssize_t r = recv(c->fd, p, n, 0);
    return r > 0 ? r : -1;
}

static bool conn_write(conn *c, const void *p, size_t n) {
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
    long r = conn_read(c, c->buf + c->len, c->cap - c->len);
    if (r <= 0) return false;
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
    return respond_text(c, 404, "not found", head);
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
        bool keep = handle(c, method, path, headers, body, body_len);
        free(head);
        free(body);
        if (!keep) return;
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
            serve(c);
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

ts_server *ts_server_start(const char *cert_file, const char *key_file) {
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
