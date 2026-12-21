/*
 * Gabriel implementation: one network thread per client drives all transfers
 * through libcurl's multi interface (curl_multi_perform + curl_multi_poll).
 * Other threads only touch the client under `lock`: they queue new transfers
 * and cancellation requests, then wake the network thread with
 * curl_multi_wakeup, called with the client's lock held (the multi can be replaced).
 *
 * A WebSocket is one more transfer: curl does the handshake and the framing.
 * Received frames arrive in the write callback (curl_ws_meta tells their type
 * and boundaries). Frames to send wait in a per-socket queue; the read
 * callback hands them to curl one at a time (curl_ws_start_frame) and pauses
 * the upload when the queue is empty. curl_ws_send is never used: it blocks
 * when called from a callback.
 */
#include "gabriel.h"

/* Package.swift defines GAB_CURL when a curl is linked. Without it, curl.h would
 * come from the SDK and the build would fail on a missing curl function. */
#ifndef GAB_CURL
#error "Gabriel needs the HTTP3 or NoHTTP3 trait"
#endif
#include <curl/curl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <openssl/evp.h>
#include <openssl/rand.h>
#include <openssl/sha.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>
#include <time.h>

#define GAB_VERSION "0.4.0"
#define REDIRECT_BODY_MAX (64u << 10) /* a longer redirect body is cut off: its request is followed at once */
#define WS_MAX_MESSAGE (16u << 20)    /* larger messages close the socket with 1009 */
#define WS_CLOSE_TIMEOUT 2.0          /* seconds to wait for the server's CLOSE */
#define WS_FRAGMENT (64u << 10)       /* messages are sent in frames of this size, so that
                                         PING, PONG and CLOSE can go between them */
#define WS_NOTSENT_LOWAT (128 << 10)  /* unsent bytes a WebSocket's kernel buffer may hold */
#define NO_OFFSET UINT64_MAX

/* One WebSocket frame waiting to be sent. */
typedef struct ws_frame {
    struct ws_frame *next;
    unsigned flags;                 /* CURLWS_TEXT, CURLWS_BINARY, CURLWS_CLOSE, ... */
    size_t length;
    unsigned char data[];
} ws_frame;

/* State of a WebSocket transfer. */
typedef struct ws_socket {
    struct ws_socket *next;         /* in gab_client.sockets */
    gab_task id;
    gab_ws_callbacks callbacks;

    /* guarded by the client lock */
    ws_frame *out, *out_tail;       /* messages and our CLOSE, in the order queued */
    bool closing;                   /* a CLOSE is queued or sent: nothing more may be queued */
    int close_code;                 /* code of that CLOSE, 0 for none */
    double close_deadline;          /* when closing: finish at the latest then (monotonic seconds) */

    /* network thread only */
    ws_frame *urgent, *urgent_tail; /* PONG, PING and replies, sent at the next frame boundary */
    ws_frame *sending_control;      /* control frame being handed to curl */
    size_t control_offset;          /* bytes of it handed */
    ws_frame *sending_message;      /* message being handed to curl, fragment by fragment */
    size_t message_offset;          /* bytes of it handed */
    size_t fragment_left;           /* bytes of the current fragment still to hand */
    bool paused;                    /* the read callback paused the upload */
    bool open;                      /* the 101 arrived */
    bool close_sent;                /* our CLOSE frame was started */
    bool close_received;            /* the server's CLOSE arrived */
    bool done;                      /* finish at the next loop iteration */
    bool ping_queued;               /* a PING waits in urgent */
    int peer_code, sent_code;
    char peer_reason[124];
    gab_error failure;              /* set when the socket must fail */
    const char *failure_detail;     /* static text for failure */
    int failure_code;               /* close code reported with failure, 0: 1006 */
    char accept[32];                /* the Sec-WebSocket-Accept the server must send */
    unsigned char *message;         /* fragments of the message being received */
    size_t message_length, message_cap;
    unsigned char control[125];     /* payload of the control frame being received */
    size_t control_length;
    double ping_interval;           /* 0: no PINGs */
    double handshake_deadline, next_ping, pong_deadline; /* monotonic seconds; 0: none */
    gab_client *client;
} ws_socket;

typedef struct transfer {
    struct transfer *next;
    gab_task id;
    gab_client *client;
    CURL *easy;
    struct curl_slist *request_headers; /* as the caller set them */
    struct curl_slist *hop_headers; /* in use after a redirect that left some of them out */
    char *method, *url;
    void *body;
    size_t body_length;
    bool has_body;
    bool has_file;                  /* the body is read from body_fd instead of body */
    bool has_stream;                /* the body is written by the caller while it is sent (body_stream) */
    int body_fd;
    curl_off_t file_offset;         /* where the next read of body_fd starts */
    curl_off_t progress_sent;       /* body bytes last reported to on_upload_progress */
    char file_error[128];           /* why reading body_fd failed, or "" */
    double timeout;
    uint32_t max_redirects;
    gab_tls_version tls_min, tls_max;
    gab_callbacks callbacks;

    /* redirects, which Gabriel follows itself (see follow_redirect) */
    double started;                 /* monotonic seconds when the first request was added */
    uint32_t redirects;             /* followed so far */
    bool redirecting;               /* the latest response head is a redirect to follow */
    size_t redirect_body;           /* bytes of its body dropped so far */
    bool final_head;                /* the latest response head is whole, and not a 1xx */
    bool in_head;                   /* between a status line and the blank line after it (not trailers) */
    bool https_only;                /* the first request was https: never follow to http */
    bool cross_origin;              /* a redirect left the first request's origin */
    bool body_dropped;              /* a redirect changed the method to GET */
    double hop_times[5];            /* earlier requests' name lookup, connect, TLS, first byte, total */

    gab_header *headers;            /* of the latest response head */
    size_t header_count, header_cap;
    gab_header *trailers;           /* after the latest body, when on_trailers is set */
    size_t trailer_count, trailer_cap;
    bool response_delivered;
    uint64_t bytes_received;
    char error[CURL_ERROR_SIZE];
    char trust_failure[CURL_ERROR_SIZE]; /* GAB_HTTP_3: an attempt failed on an untrusted certificate or pin */
    bool retried;                   /* GAB_HTTP_3: sent again after a write met a closed connection */
    ws_socket *ws;                  /* non-NULL for a WebSocket */
    bool recv_paused;               /* on_body paused curl's receiving */
    bool send_paused;               /* stream_read paused curl's sending */
    uint64_t wanted;                /* offset last passed to on_body_wanted, NO_OFFSET for none */
    bool trailers_sent;             /* curl took the stream's trailers */
    bool stream_eof;                /* stream_read handed curl the end of the body */

    /* guarded by the client lock */
    bool pause_requested;           /* gab_client_pause_response: deliver no more of the body */
    unsigned char *stream;          /* body_stream: bytes written that curl has not taken yet */
    size_t stream_pos, stream_length, stream_cap; /* they are stream[stream_pos..stream_length] */
    uint64_t stream_offset;         /* where stream[stream_pos] is in the body */
    bool stream_ended;              /* gab_client_end_body was called */
    bool stream_dropped;            /* a redirect turned the request into GET: writes are dropped */
    struct curl_slist *stream_trailers; /* to send after the body, until curl takes them */
} transfer;

struct gab_client {
    CURLM *multi;                  /* HTTP transfers, limited per host */
    CURLM *ws_multi;               /* WebSockets: each needs its own connection, so no limit.
                                      Network thread only: made for the first WebSocket, so a
                                      client without one never runs or polls it */
    pthread_t thread;
    pthread_mutex_t lock;

    /* guarded by lock */
    transfer *queued;              /* started, not yet seen by the network thread (newest first) */
    transfer **live;                /* not completed yet: their guarded fields may be used */
    size_t live_count, live_cap;
    gab_task *cancels;
    size_t cancel_count, cancel_cap;
    ws_socket *sockets;             /* WebSockets that have not completed yet */
    gab_task next_id;
    bool stopping;
    bool reset_requested;          /* gab_client_reset_connections was called */
    bool detach_on_exit;           /* destroyed from its own network thread */

    /* network thread only */
    transfer *running;
    struct curl_waitfd *wait_fds;  /* sockets of ws_multi, for curl_multi_poll */
    unsigned int wait_cap;

    /* immutable after create */
    char *user_agent, *ca_file, *pin;
    double connect_timeout;
    long max_connections_per_host;
    double ws_ping_interval;
    gab_http_version http_version;
};

/* ---- small helpers -------------------------------------------------------- */

static char *dup_or_null(const char *s) { return s ? strdup(s) : NULL; }

static double now_seconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void push_id(gab_task **list, size_t *count, size_t *cap, gab_task id) {
    if (*count == *cap) {
        *cap = *cap ? *cap * 2 : 16;
        *list = realloc(*list, *cap * sizeof **list);
    }
    (*list)[(*count)++] = id;
}

/* c->live, with the client lock held */
static void push_live(gab_client *c, transfer *t) {
    if (c->live_count == c->live_cap) {
        c->live_cap = c->live_cap ? c->live_cap * 2 : 16;
        c->live = realloc(c->live, c->live_cap * sizeof *c->live);
    }
    c->live[c->live_count++] = t;
}

static void remove_live(gab_client *c, const transfer *t) {
    for (size_t i = 0; i < c->live_count; i++) {
        if (c->live[i] == t) {
            c->live[i] = c->live[--c->live_count];
            return;
        }
    }
}

static transfer *find_live(const gab_client *c, gab_task id) {
    for (size_t i = 0; i < c->live_count; i++)
        if (c->live[i]->id == id) return c->live[i];
    return NULL;
}

static pthread_once_t global_once = PTHREAD_ONCE_INIT;
static char version_string[256];

static void global_init(void) {
    curl_global_init(CURL_GLOBAL_DEFAULT);
    snprintf(version_string, sizeof version_string, "Gabriel/%s %s", GAB_VERSION, curl_version());
}

const char *gab_version(void) {
    pthread_once(&global_once, global_init);
    return version_string;
}

const char *gab_error_name(gab_error error) {
    switch (error) {
    case GAB_OK: return "ok";
    case GAB_ERR_INVALID_ARGUMENT: return "invalid_argument";
    case GAB_ERR_CANCELLED: return "cancelled";
    case GAB_ERR_TIMEOUT: return "timeout";
    case GAB_ERR_RESOLVE: return "resolve";
    case GAB_ERR_CONNECT: return "connect";
    case GAB_ERR_TLS: return "tls";
    case GAB_ERR_TOO_MANY_REDIRECTS: return "too_many_redirects";
    case GAB_ERR_SEND: return "send";
    case GAB_ERR_RECEIVE: return "receive";
    case GAB_ERR_PROTOCOL: return "protocol";
    case GAB_ERR_INTERNAL: return "internal";
    case GAB_ERR_HANDSHAKE: return "handshake";
    }
    return "unknown";
}

/* curl's failure messages (failf) for a certificate or a pin that is not trusted, in
   vtls/openssl.c and vtls/apple.c. Exact beginnings: on_debug also sees curl's info lines,
   such as "SSL certificate verified via OpenSSL." */
static bool is_trust_failure(const char *message) {
    static const char *const prefixes[] = {
        "SSL certificate problem: ",
        "SSL certificate verification failed",
        "SSL certificate OpenSSL verify result: ",
        "SSL certificate revocation reason: ",
        "SSL: public key does not match pinned public key",
        "SSL: no alternative certificate subject name matches",
        "SSL: certificate subject name '",
        "SSL: unable to obtain common name from peer certificate",
        "SSL: Certificate issuer check failed",
        "Apple SecTrust verification failed",
    };
    for (size_t i = 0; i < sizeof prefixes / sizeof *prefixes; i++)
        if (!strncmp(message, prefixes[i], strlen(prefixes[i]))) return true;
    return false;
}

static gab_error map_error(CURLcode code) {
    switch (code) {
    case CURLE_OK: return GAB_OK;
    case CURLE_OPERATION_TIMEDOUT: return GAB_ERR_TIMEOUT;
    case CURLE_COULDNT_RESOLVE_HOST:
    case CURLE_COULDNT_RESOLVE_PROXY: return GAB_ERR_RESOLVE;
    case CURLE_COULDNT_CONNECT: return GAB_ERR_CONNECT;
    case CURLE_SSL_CONNECT_ERROR:
    case CURLE_PEER_FAILED_VERIFICATION:
    case CURLE_SSL_CERTPROBLEM:
    case CURLE_SSL_CIPHER:
    case CURLE_SSL_CACERT_BADFILE:
    case CURLE_SSL_PINNEDPUBKEYNOTMATCH:
    case CURLE_SSL_ISSUER_ERROR:
    case CURLE_SSL_CRL_BADFILE:
    case CURLE_SSL_INVALIDCERTSTATUS: return GAB_ERR_TLS;
    case CURLE_TOO_MANY_REDIRECTS: return GAB_ERR_TOO_MANY_REDIRECTS;
    case CURLE_SEND_ERROR: return GAB_ERR_SEND;
    case CURLE_RECV_ERROR:
    case CURLE_PARTIAL_FILE:
    case CURLE_GOT_NOTHING: return GAB_ERR_RECEIVE;
    case CURLE_UNSUPPORTED_PROTOCOL:
    case CURLE_URL_MALFORMAT:
    case CURLE_WEIRD_SERVER_REPLY:
    case CURLE_BAD_CONTENT_ENCODING:
    case CURLE_HTTP2:
    case CURLE_HTTP2_STREAM:
    case CURLE_HTTP3: return GAB_ERR_PROTOCOL;
    case CURLE_QUIC_CONNECT_ERROR: return GAB_ERR_CONNECT;
    case CURLE_ABORTED_BY_CALLBACK: return GAB_ERR_CANCELLED;
    default: return GAB_ERR_INTERNAL;
    }
}

/* Only absolute http:// and https:// URLs are accepted; with websocket also
 * ws:// and wss://. Returns the URL to use (http becomes ws for a WebSocket),
 * to be freed, or NULL. */
static char *checked_url(const char *url, bool websocket) {
    if (!url || !*url) return NULL;
    CURLU *u = curl_url();
    char *scheme = NULL, *result = NULL;
    if (curl_url_set(u, CURLUPART_URL, url, 0) == CURLUE_OK &&
        curl_url_get(u, CURLUPART_SCHEME, &scheme, 0) == CURLUE_OK) {
        bool http = !strcasecmp(scheme, "http"), https = !strcasecmp(scheme, "https");
        bool ws = !strcasecmp(scheme, "ws"), wss = !strcasecmp(scheme, "wss");
        if (!websocket && (http || https)) {
            result = strdup(url);
        } else if (websocket && (http || https || ws || wss)) {
            char *full = NULL;
            curl_url_set(u, CURLUPART_SCHEME, http || ws ? "ws" : "wss", 0);
            if (curl_url_get(u, CURLUPART_URL, &full, 0) == CURLUE_OK) result = strdup(full);
            curl_free(full);
        }
    }
    curl_free(scheme);
    curl_url_cleanup(u);
    return result;
}

/* ---- defaults --------------------------------------------------------------- */

gab_config gab_config_default(void) {
    gab_config c;
    memset(&c, 0, sizeof c);
    c.connect_timeout = 15;
    c.max_connections_per_host = 6;
    return c;
}

gab_request gab_request_make(const char *method, const char *url) {
    gab_request r;
    memset(&r, 0, sizeof r);
    r.method = method ? method : "GET";
    r.url = url;
    r.timeout = 60;
    r.max_redirects = 10;
    return r;
}

/* ---- transfers -------------------------------------------------------------- */

static void free_fields(gab_header *fields, size_t *count) {
    for (size_t i = 0; i < *count; i++) {
        free((char *)fields[i].name);
        free((char *)fields[i].value);
    }
    *count = 0;
}

static void clear_headers(transfer *t) {
    free_fields(t->headers, &t->header_count);
    free_fields(t->trailers, &t->trailer_count);
}

static void add_field(gab_header **fields, size_t *count, size_t *cap, const char *name, size_t name_length,
                      const char *value, size_t value_length) {
    if (*count == *cap) {
        *cap = *cap ? *cap * 2 : 16;
        *fields = realloc(*fields, *cap * sizeof **fields);
    }
    (*fields)[(*count)++] = (gab_header){strndup(name, name_length), strndup(value, value_length)};
}

static void frames_free(ws_frame *f) {
    while (f) {
        ws_frame *next = f->next;
        free(f);
        f = next;
    }
}

static void transfer_free(transfer *t) {
    if (t->easy) curl_easy_cleanup(t->easy);
    if (t->ws) {
        frames_free(t->ws->out);
        frames_free(t->ws->urgent);
        free(t->ws->sending_control);
        free(t->ws->sending_message);
        free(t->ws->message);
        free(t->ws);
    }
    curl_slist_free_all(t->request_headers);
    curl_slist_free_all(t->hop_headers);
    clear_headers(t);
    free(t->headers);
    free(t->trailers);
    free(t->method);
    free(t->url);
    free(t->body);
    if (t->has_file) close(t->body_fd);
    free(t->stream);
    curl_slist_free_all(t->stream_trailers);
    free(t);
}

static void deliver_response(transfer *t) {
    if (t->response_delivered) return;
    t->response_delivered = true;
    void (*callback)(void *, const gab_response *) = t->ws ? t->ws->callbacks.on_open : t->callbacks.on_response;
    if (!callback) return;
    long status = 0, version = 0;
    char *url = NULL;
    curl_easy_getinfo(t->easy, CURLINFO_RESPONSE_CODE, &status);
    curl_easy_getinfo(t->easy, CURLINFO_HTTP_VERSION, &version);
    curl_easy_getinfo(t->easy, CURLINFO_EFFECTIVE_URL, &url);
    gab_response r = {
        .status = (int)status,
        .http_version = version == CURL_HTTP_VERSION_1_0   ? 10
                        : version == CURL_HTTP_VERSION_2_0 ? 20
                        : version == CURL_HTTP_VERSION_3   ? 30
                                                           : 11,
        .url = url ? url : t->url,
        .headers = t->headers,
        .header_count = t->header_count,
    };
    callback(t->ws ? t->ws->callbacks.context : t->callbacks.context, &r);
}

static void ws_opened(transfer *t);

/* Whether a header of the latest response contains token, ignoring case. */
static bool header_has(const transfer *t, const char *name, const char *token) {
    size_t tl = strlen(token);
    for (size_t i = 0; i < t->header_count; i++) {
        if (strcasecmp(t->headers[i].name, name)) continue;
        for (const char *v = t->headers[i].value; *v; v++)
            if (!strncasecmp(v, token, tl)) return true;
    }
    return false;
}

/* Checks a 101 answer to a WebSocket handshake; returns NULL or what is wrong. */
static const char *ws_check_handshake(const transfer *t) {
    if (!header_has(t, "Upgrade", "websocket")) return "WebSocket handshake without Upgrade: websocket";
    if (!header_has(t, "Connection", "upgrade")) return "WebSocket handshake without Connection: Upgrade";
    for (size_t i = 0; i < t->header_count; i++) {
        if (!strcasecmp(t->headers[i].name, "Sec-WebSocket-Accept"))
            return strcmp(t->headers[i].value, t->ws->accept) ? "WebSocket handshake with a wrong Sec-WebSocket-Accept" : NULL;
    }
    return "WebSocket handshake without Sec-WebSocket-Accept";
}

static size_t on_header(char *line, size_t size, size_t count, void *user) {
    transfer *t = user;
    size_t len = size * count;
    if (len >= 5 && !strncmp(line, "HTTP/", 5)) { /* a new response head starts (redirect, 100-continue) */
        clear_headers(t);
        t->in_head = true;
        t->final_head = false;
        return len;
    }
    if (!t->ws && (line[0] == '\r' || line[0] == '\n')) { /* end of a response head, or of trailers */
        if (!t->in_head) return len; /* trailers come after the body: they decide nothing */
        t->in_head = false;
        long status = 0;
        curl_easy_getinfo(t->easy, CURLINFO_RESPONSE_CODE, &status);
        t->final_head = status >= 200;
        /* the redirects browsers follow (Fetch); 300 and 304 go to the caller. curl works out
           where it would go (CURLINFO_REDIRECT_URL) only once the transfer is done */
        t->redirecting = t->max_redirects > 0 && (status == 301 || status == 302 || status == 303 || status == 307 ||
                                                  status == 308) && header_has(t, "Location", "");
        t->redirect_body = 0;
        return len;
    }
    if (t->ws && !t->ws->open && (line[0] == '\r' || line[0] == '\n')) { /* end of a response head */
        long status = 0;
        curl_easy_getinfo(t->easy, CURLINFO_RESPONSE_CODE, &status);
        if (status != 101) return len;
        const char *problem = ws_check_handshake(t);
        if (problem) { /* RFC 6455 4.1: fail the connection */
            t->ws->failure = GAB_ERR_HANDSHAKE;
            t->ws->failure_detail = problem;
            return 0;
        }
        ws_opened(t);
        return len;
    }
    char *colon = memchr(line, ':', len);
    if (!colon) return len;
    const char *v = colon + 1, *end = line + len;
    while (v < end && (*v == ' ' || *v == '\t')) v++;
    while (end > v && (end[-1] == '\r' || end[-1] == '\n' || end[-1] == ' ')) end--;
    if (!t->in_head) { /* after the body: a trailer, never a header, dropped without on_trailers */
        if (t->callbacks.on_trailers)
            add_field(&t->trailers, &t->trailer_count, &t->trailer_cap, line, (size_t)(colon - line), v,
                      (size_t)(end - v));
    } else {
        add_field(&t->headers, &t->header_count, &t->header_cap, line, (size_t)(colon - line), v, (size_t)(end - v));
    }
    return len;
}

static bool response_paused(transfer *t) {
    gab_client *c = t->client;
    pthread_mutex_lock(&c->lock);
    bool paused = t->pause_requested;
    pthread_mutex_unlock(&c->lock);
    return paused;
}

static size_t on_body(char *data, size_t size, size_t count, void *user) {
    transfer *t = user;
    size_t len = size * count;
    if (t->redirecting) { /* the body of a redirect is never delivered, nor read in full */
        t->redirect_body += len;
        return t->redirect_body > REDIRECT_BODY_MAX ? CURL_WRITEFUNC_ERROR : len;
    }
    deliver_response(t);
    if (len && response_paused(t)) { /* curl keeps the data and passes it again once resumed */
        t->recv_paused = true;
        return CURL_WRITEFUNC_PAUSE;
    }
    t->bytes_received += len;
    if (t->callbacks.on_data && len) t->callbacks.on_data(t->callbacks.context, data, len);
    return len;
}

static double seconds(CURL *easy, CURLINFO info) {
    curl_off_t us = 0;
    curl_easy_getinfo(easy, info, &us);
    return (double)us / 1e6;
}

/* ---- WebSocket frames (network thread unless noted) --------------------------- */

static ws_frame *frame_make(unsigned flags, const void *data, size_t length) {
    ws_frame *f = malloc(sizeof *f + (length ? length : 1));
    f->next = NULL;
    f->flags = flags;
    f->length = length;
    if (length) memcpy(f->data, data, length);
    return f;
}

static void frame_push(ws_frame **head, ws_frame **tail, ws_frame *f) {
    f->next = NULL;
    if (*tail) (*tail)->next = f;
    else *head = f;
    *tail = f;
}

static ws_frame *frame_pop(ws_frame **head, ws_frame **tail) {
    ws_frame *f = *head;
    if (f) {
        *head = f->next;
        if (!*head) *tail = NULL;
    }
    return f;
}

/* A CLOSE frame: two bytes of code, then the reason cut to 123 bytes at a UTF-8 boundary. */
static ws_frame *close_frame(int code, const char *reason) {
    unsigned char payload[125];
    size_t n = 0;
    if (code) {
        payload[0] = (unsigned char)(code >> 8);
        payload[1] = (unsigned char)code;
        n = 2;
        size_t rl = reason ? strlen(reason) : 0;
        if (rl > 123) {
            rl = 123;
            while (rl > 0 && ((unsigned char)reason[rl] & 0xC0) == 0x80) rl--;
        }
        if (rl) memcpy(payload + 2, reason, rl);
        n += rl;
    }
    return frame_make(CURLWS_CLOSE, payload, n);
}

/* Whether bytes are well-formed UTF-8 (RFC 3629): no overlong forms, surrogates
 * or code points above U+10FFFF. */
static bool utf8_valid(const unsigned char *p, size_t n) {
    size_t i = 0;
    while (i < n) {
        unsigned char b = p[i];
        size_t need;
        unsigned char lo = 0x80, hi = 0xBF;
        if (b < 0x80) { i++; continue; }
        else if (b >= 0xC2 && b <= 0xDF) need = 1;
        else if (b == 0xE0) { need = 2; lo = 0xA0; }
        else if (b == 0xED) { need = 2; hi = 0x9F; }
        else if (b >= 0xE1 && b <= 0xEF) need = 2;
        else if (b == 0xF0) { need = 3; lo = 0x90; }
        else if (b >= 0xF1 && b <= 0xF3) need = 3;
        else if (b == 0xF4) { need = 3; hi = 0x8F; }
        else return false;
        if (n - i - 1 < need) return false;
        if (p[i + 1] < lo || p[i + 1] > hi) return false;
        for (size_t k = 2; k <= need; k++)
            if (p[i + k] < 0x80 || p[i + k] > 0xBF) return false;
        i += need + 1;
    }
    return true;
}

/* Close codes that may appear in a CLOSE frame (RFC 6455 7.4). */
static bool close_code_valid(int code) {
    return (code >= 1000 && code <= 1003) || (code >= 1007 && code <= 1014) || (code >= 3000 && code <= 4999);
}

/* Fails the socket with a close code: sends a CLOSE with it unless one was sent. */
static void ws_fail(ws_socket *w, gab_error error, int code, const char *detail);

/* Marks a socket as closing with code: nothing more may be queued, and it
 * finishes WS_CLOSE_TIMEOUT from now at the latest. Call with the client lock held. */
static void ws_mark_closing(ws_socket *w, int code) {
    w->closing = true;
    w->close_code = code ? code : 1005;
    w->close_deadline = now_seconds() + WS_CLOSE_TIMEOUT;
}

/* Queues our CLOSE ahead of the messages not yet sent; nothing may be queued after it. */
static void ws_close_now(ws_socket *w, int code, const char *reason) {
    pthread_mutex_lock(&w->client->lock);
    if (!w->closing) ws_mark_closing(w, code);
    pthread_mutex_unlock(&w->client->lock);
    if (!w->close_sent) frame_push(&w->urgent, &w->urgent_tail, close_frame(code, reason));
}

static void ws_opened(transfer *t) {
    ws_socket *w = t->ws;
    w->open = true;
    w->handshake_deadline = 0;
    if (w->ping_interval > 0) w->next_ping = now_seconds() + w->ping_interval;
    deliver_response(t);
}

static void ws_fail(ws_socket *w, gab_error error, int code, const char *detail) {
    if (w->failure) return;
    w->failure = error;
    w->failure_code = code;
    w->failure_detail = detail;
    free(w->message);
    w->message = NULL;
    w->message_length = w->message_cap = 0;
    if (w->close_sent) w->done = true;
    else ws_close_now(w, code, detail);
}

/* The server's CLOSE frame, complete in w->control. */
static void ws_peer_close(ws_socket *w) {
    int code = w->control_length >= 2 ? w->control[0] << 8 | w->control[1] : 0;
    if (w->control_length == 1 || (w->control_length >= 2 && !close_code_valid(code))) {
        w->close_received = true;
        ws_fail(w, GAB_ERR_PROTOCOL, 1002, "invalid close frame from the server");
        return;
    }
    if (w->control_length > 2 && !utf8_valid(w->control + 2, w->control_length - 2)) {
        w->close_received = true;
        ws_fail(w, GAB_ERR_PROTOCOL, 1007, "close reason is not UTF-8");
        return;
    }
    w->close_received = true;
    w->peer_code = 1005; /* no status code */
    if (w->control_length >= 2) {
        w->peer_code = w->control[0] << 8 | w->control[1];
        size_t rl = w->control_length - 2;
        memcpy(w->peer_reason, w->control + 2, rl);
        w->peer_reason[rl] = 0;
    }
    if (w->close_sent) {
        w->done = true; /* the answer to our CLOSE: finish now, even if ours is still going out */
        return;
    }
    /* echo the code; curl does not answer a CLOSE itself */
    ws_close_now(w, w->peer_code == 1005 ? 0 : w->peer_code, NULL);
}

/* Received payload: frames of messages and control frames, in pieces of up to 64 KiB. */
static size_t ws_on_write(char *data, size_t size, size_t count, void *user) {
    transfer *t = user;
    ws_socket *w = t->ws;
    size_t len = size * count;
    const struct curl_ws_frame *meta = curl_ws_meta(t->easy);
    if (!meta) return len;
    t->bytes_received += len;

    if (meta->flags & (CURLWS_PING | CURLWS_PONG | CURLWS_CLOSE)) {
        if (meta->offset == 0) w->control_length = 0;
        size_t n = len < sizeof w->control - w->control_length ? len : sizeof w->control - w->control_length;
        memcpy(w->control + w->control_length, data, n);
        w->control_length += n;
        if (meta->bytesleft > 0) return len;
        if (meta->flags & CURLWS_PING) {
            /* curl's own answer waits while the upload is paused, so answer here */
            if (!w->close_sent && !w->close_received)
                frame_push(&w->urgent, &w->urgent_tail, frame_make(CURLWS_PONG, w->control, w->control_length));
        } else if (meta->flags & CURLWS_PONG) {
            w->pong_deadline = 0;
        } else {
            ws_peer_close(w);
        }
        return len;
    }

    if (w->close_received || w->failure) return len;
    if (w->message_length + len > WS_MAX_MESSAGE) {
        ws_fail(w, GAB_ERR_PROTOCOL, 1009, "message larger than 16 MiB");
        return len;
    }
    if (w->message_length + len > w->message_cap) {
        size_t cap = w->message_cap ? w->message_cap : 4096;
        while (cap < w->message_length + len) cap *= 2;
        w->message = realloc(w->message, cap);
        w->message_cap = cap;
    }
    if (len) memcpy(w->message + w->message_length, data, len);
    w->message_length += len;
    if (meta->bytesleft == 0 && !(meta->flags & CURLWS_CONT)) {
        gab_ws_type type = meta->flags & CURLWS_BINARY ? GAB_WS_BINARY : GAB_WS_TEXT;
        size_t length = w->message_length;
        w->message_length = 0;
        if (type == GAB_WS_TEXT && !utf8_valid(w->message, length)) {
            ws_fail(w, GAB_ERR_PROTOCOL, 1007, "text message is not UTF-8");
            return len;
        }
        if (w->callbacks.on_message) w->callbacks.on_message(w->callbacks.context, type, w->message, length);
        if (w->message_cap > (1u << 20)) { /* do not keep a large buffer around */
            free(w->message);
            w->message = NULL;
            w->message_cap = 0;
        }
    }
    return len;
}

/* Starts a control frame (PING, PONG, CLOSE) taken from a queue. */
static bool ws_start_control(transfer *t, ws_frame *f) {
    ws_socket *w = t->ws;
    if (curl_ws_start_frame(t->easy, f->flags, (curl_off_t)f->length) != CURLE_OK) {
        free(f);
        return false;
    }
    if (f->flags & CURLWS_CLOSE) {
        w->close_sent = true;
        w->sent_code = f->length >= 2 ? (f->data[0] << 8 | f->data[1]) : 1005;
    }
    if (f->flags & CURLWS_PING) { /* the PONG is due one interval after the PING leaves */
        w->ping_queued = false;
        w->pong_deadline = now_seconds() + w->ping_interval;
    }
    w->sending_control = f;
    w->control_offset = 0;
    return true;
}

/* Hands the queued frames to curl: messages in fragments of WS_FRAGMENT, control
 * frames between fragments. Pauses the upload when there is nothing to send. */
static size_t ws_on_read(char *buf, size_t size, size_t count, void *user) {
    transfer *t = user;
    ws_socket *w = t->ws;
    size_t room = size * count;
    if (!w->sending_control && !w->fragment_left) { /* at a frame boundary */
        ws_frame *f = frame_pop(&w->urgent, &w->urgent_tail);
        if (f) {
            if (!ws_start_control(t, f)) goto fail;
        } else {
            if (w->close_sent) return 0; /* nothing follows a CLOSE: end the upload */
            if (!w->sending_message) {
                pthread_mutex_lock(&w->client->lock);
                f = frame_pop(&w->out, &w->out_tail);
                pthread_mutex_unlock(&w->client->lock);
                if (!f) {
                    w->paused = true;
                    return CURL_READFUNC_PAUSE;
                }
                if (f->flags & CURLWS_CLOSE) {
                    if (!ws_start_control(t, f)) goto fail;
                } else {
                    w->sending_message = f;
                    w->message_offset = 0;
                }
            }
            ws_frame *m = w->sending_message;
            if (m) {
                size_t n = m->length - w->message_offset;
                if (n > WS_FRAGMENT) n = WS_FRAGMENT;
                bool last = w->message_offset + n == m->length;
                if (curl_ws_start_frame(t->easy, m->flags | (last ? 0 : CURLWS_CONT), (curl_off_t)n) != CURLE_OK) goto fail;
                w->fragment_left = n;
                if (!n) { /* an empty message is one empty frame */
                    free(m);
                    w->sending_message = NULL;
                    return 0;
                }
            }
        }
    }
    if (w->sending_control) {
        ws_frame *f = w->sending_control;
        size_t n = f->length - w->control_offset;
        if (n > room) n = room;
        if (n) memcpy(buf, f->data + w->control_offset, n);
        w->control_offset += n;
        if (w->control_offset == f->length) {
            free(f);
            w->sending_control = NULL;
        }
        return n;
    }
    ws_frame *m = w->sending_message;
    size_t n = w->fragment_left < room ? w->fragment_left : room;
    memcpy(buf, m->data + w->message_offset, n);
    w->message_offset += n;
    w->fragment_left -= n;
    if (!w->fragment_left && w->message_offset == m->length) {
        free(m);
        w->sending_message = NULL;
    }
    return n;
fail:
    w->failure = GAB_ERR_SEND;
    return CURL_READFUNC_ABORT;
}

/* Limits the unsent data in a WebSocket's kernel send buffer. The buffer grows
 * to megabytes on its own, and a PING written behind them waits until they are
 * sent: on a slow uplink, longer than the PONG deadline. With the limit the
 * socket stays unwritable while more is unsent, so the next fragment waits in
 * ws_on_read and a control frame goes out after at most a few hundred KiB. */
static int ws_on_socket(void *user, curl_socket_t fd, curlsocktype purpose) {
    (void)user;
#ifdef TCP_NOTSENT_LOWAT
    if (purpose == CURLSOCKTYPE_IPCXN) {
        int lowat = WS_NOTSENT_LOWAT;
        setsockopt(fd, IPPROTO_TCP, TCP_NOTSENT_LOWAT, &lowat, sizeof lowat); /* best effort */
    }
#else
    (void)fd;
    (void)purpose;
#endif
    return CURL_SOCKOPT_OK;
}

/* GAB_HTTP_3 only: every message curl writes for the transfer, to see each connection
   attempt's failure. The error buffer is not enough: it keeps only the first failure, and
   curl clears it when the TCP attempt starts, so the QUIC attempt's failure (refused,
   send error) can hide the TCP attempt's certificate failure, or the other way round. */
static int on_debug(CURL *easy, curl_infotype type, char *data, size_t size, void *user) {
    (void)easy;
    transfer *t = user;
    if (type != CURLINFO_TEXT || t->response_delivered || t->trust_failure[0]) return 0;
    size_t n = size < CURL_ERROR_SIZE - 1 ? size : CURL_ERROR_SIZE - 1;
    char line[CURL_ERROR_SIZE];
    memcpy(line, data, n);
    while (n && (line[n - 1] == '\n' || line[n - 1] == '\r')) n--;
    line[n] = '\0';
    if (is_trust_failure(line)) memcpy(t->trust_failure, line, n + 1);
    return 0;
}

/* Whether t's request sends a body (POST always does, maybe an empty one). */
static bool sends_body(const transfer *t) { return t->has_body || !strcmp(t->method, "POST"); }

/* Reads the body file. A failure ends the transfer with GAB_ERR_INTERNAL and file_error
 * (see network_main), not as a cancellation, which is what curl makes of the abort. */
static size_t file_read(char *buf, size_t size, size_t count, void *user) {
    transfer *t = user;
    ssize_t n;
    do n = pread(t->body_fd, buf, size * count, (off_t)t->file_offset);
    while (n < 0 && errno == EINTR);
    if (n < 0) {
        snprintf(t->file_error, sizeof t->file_error, "could not read the body file: %s", strerror(errno));
        return CURL_READFUNC_ABORT;
    }
    if (n == 0 && size * count > 0 && (uint64_t)t->file_offset < (uint64_t)t->body_length) {
        snprintf(t->file_error, sizeof t->file_error, "could not read the body file: it got shorter while it was sent");
        return CURL_READFUNC_ABORT;
    }
    t->file_offset += n;
    return (size_t)n;
}

static int file_seek(void *user, curl_off_t offset, int origin) {
    transfer *t = user;
    if (origin != SEEK_SET || offset < 0) return CURL_SEEKFUNC_CANTSEEK;
    t->file_offset = offset;
    /* curl sends the body again (a retry on a new connection): so does the progress, from 0 */
    if (offset == 0) t->progress_sent = 0;
    return CURL_SEEKFUNC_OK;
}

/* Hands curl the body bytes the caller has written (body_stream). Asks for more with
 * on_body_wanted once every byte written was taken, and pauses the upload while none are
 * written; resume_paused resumes it when some are. */
static size_t stream_read(char *buf, size_t size, size_t count, void *user) {
    transfer *t = user;
    gab_client *c = t->client;
    size_t n = size * count;
    pthread_mutex_lock(&c->lock);
    if (n > t->stream_length - t->stream_pos) n = t->stream_length - t->stream_pos;
    if (n) memcpy(buf, t->stream + t->stream_pos, n);
    t->stream_pos += n;
    t->stream_offset += n;
    if (t->stream_pos == t->stream_length) t->stream_pos = t->stream_length = 0;
    bool empty = t->stream_length == 0, ended = t->stream_ended;
    uint64_t offset = t->stream_offset;
    pthread_mutex_unlock(&c->lock);
    if (!n && ended) { /* the end of the body; curl asks for the trailers next */
        t->stream_eof = true;
        return 0;
    }
    if (empty && !ended && t->wanted != offset) {
        t->wanted = offset;
        t->callbacks.on_body_wanted(t->callbacks.context, t->id, offset);
    }
    if (n) return n;
    t->send_paused = true;
    return CURL_READFUNC_PAUSE;
}

/* The body must be sent again from offset (a redirect that keeps it, or a request sent
 * again on a new connection): drops what was written, and asks for it again. */
static void stream_rewind(transfer *t, uint64_t offset) {
    gab_client *c = t->client;
    pthread_mutex_lock(&c->lock);
    t->stream_pos = t->stream_length = 0;
    t->stream_offset = offset;
    t->stream_ended = false;
    curl_slist_free_all(t->stream_trailers);
    t->stream_trailers = NULL;
    pthread_mutex_unlock(&c->lock);
    t->wanted = NO_OFFSET;
    t->trailers_sent = false;
    t->stream_eof = false;
}

static int stream_seek(void *user, curl_off_t offset, int origin) {
    transfer *t = user;
    if (origin != SEEK_SET || offset < 0) return CURL_SEEKFUNC_CANTSEEK;
    stream_rewind(t, (uint64_t)offset);
    if (offset == 0) t->progress_sent = 0;
    return CURL_SEEKFUNC_OK;
}

/* Called by curl after the last chunk of a chunked body; curl frees the list. */
static int stream_send_trailers(struct curl_slist **list, void *user) {
    transfer *t = user;
    gab_client *c = t->client;
    pthread_mutex_lock(&c->lock);
    *list = t->stream_trailers;
    t->stream_trailers = NULL;
    pthread_mutex_unlock(&c->lock);
    t->trailers_sent = true;
    return CURL_TRAILERFUNC_OK;
}

/* Whether curl read the end of a body that the caller ended with trailers, and did not send
 * them: it sends them only after a chunked body, so not over HTTP/2 or HTTP/3. Not when the
 * response came before curl read the end of the body (an early 413, say): then the rest of
 * the body was not sent either, and the response says why. */
static bool stream_trailers_lost(transfer *t) {
    gab_client *c = t->client;
    pthread_mutex_lock(&c->lock);
    bool lost = t->stream_eof && t->stream_trailers != NULL && !t->trailers_sent;
    pthread_mutex_unlock(&c->lock);
    return lost;
}

static int on_progress(void *user, curl_off_t dltotal, curl_off_t dlnow, curl_off_t ultotal, curl_off_t ulnow) {
    (void)dltotal, (void)dlnow, (void)ultotal;
    transfer *t = user;
    if (ulnow < t->progress_sent) t->progress_sent = 0; /* curl sends a body in memory again */
    if (t->has_body && ulnow > t->progress_sent) {
        t->progress_sent = ulnow;
        /* body_length 0 for a body_stream: its length is not known */
        t->callbacks.on_upload_progress(t->callbacks.context, (uint64_t)ulnow, (uint64_t)t->body_length);
    }
    return 0;
}

/* Sets the method and the body of t's next request. */
static void set_method(transfer *t) {
    CURL *e = t->easy;
    if (!strcmp(t->method, "HEAD")) {
        curl_easy_setopt(e, CURLOPT_NOBODY, 1L);
    } else if (strcmp(t->method, "GET") || t->has_body) {
        curl_easy_setopt(e, CURLOPT_CUSTOMREQUEST, t->method);
    }
    if (t->has_file) { /* POST from the read callback: no POSTFIELDS */
        curl_easy_setopt(e, CURLOPT_POST, 1L);
        curl_easy_setopt(e, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)t->body_length);
        curl_easy_setopt(e, CURLOPT_READFUNCTION, file_read);
        curl_easy_setopt(e, CURLOPT_READDATA, t);
        curl_easy_setopt(e, CURLOPT_SEEKFUNCTION, file_seek);
        curl_easy_setopt(e, CURLOPT_SEEKDATA, t);
    } else if (t->has_stream) { /* -1: chunked over HTTP/1.1 */
        curl_easy_setopt(e, CURLOPT_POST, 1L);
        curl_easy_setopt(e, CURLOPT_POSTFIELDSIZE_LARGE, t->body_length ? (curl_off_t)t->body_length : (curl_off_t)-1);
        curl_easy_setopt(e, CURLOPT_READFUNCTION, stream_read);
        curl_easy_setopt(e, CURLOPT_READDATA, t);
        curl_easy_setopt(e, CURLOPT_SEEKFUNCTION, stream_seek);
        curl_easy_setopt(e, CURLOPT_SEEKDATA, t);
        curl_easy_setopt(e, CURLOPT_TRAILERFUNCTION, stream_send_trailers);
        curl_easy_setopt(e, CURLOPT_TRAILERDATA, t);
    } else if (sends_body(t)) {
        curl_easy_setopt(e, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)t->body_length);
        curl_easy_setopt(e, CURLOPT_POSTFIELDS, t->body ? t->body : "");
    }
    if (t->callbacks.on_upload_progress) {
        curl_easy_setopt(e, CURLOPT_XFERINFOFUNCTION, on_progress);
        curl_easy_setopt(e, CURLOPT_XFERINFODATA, t);
        curl_easy_setopt(e, CURLOPT_NOPROGRESS, 0L);
    }
}

static void configure(gab_client *c, transfer *t) {
    CURL *e = t->easy = curl_easy_init();
    curl_easy_setopt(e, CURLOPT_PRIVATE, t);
    curl_easy_setopt(e, CURLOPT_URL, t->url);
    curl_easy_setopt(e, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(e, CURLOPT_TCP_KEEPALIVE, 1L);
    curl_easy_setopt(e, CURLOPT_ERRORBUFFER, t->error);
    curl_easy_setopt(e, CURLOPT_HEADERFUNCTION, on_header);
    curl_easy_setopt(e, CURLOPT_HEADERDATA, t);
    curl_easy_setopt(e, CURLOPT_WRITEDATA, t);
    curl_easy_setopt(e, CURLOPT_USERAGENT, c->user_agent);
    curl_easy_setopt(e, CURLOPT_CONNECTTIMEOUT_MS, (long)(c->connect_timeout * 1000));
    if (c->ca_file) curl_easy_setopt(e, CURLOPT_CAINFO, c->ca_file); /* replaces the system store */
    else curl_easy_setopt(e, CURLOPT_SSL_OPTIONS, (long)CURLSSLOPT_NATIVE_CA);
    if (c->pin) curl_easy_setopt(e, CURLOPT_PINNEDPUBLICKEY, c->pin);
    /* Set only when it differs from curl's default (TLS 1.2, no highest, which is 1.3): curl
       reuses a connection only for a request with the same setting, so a request that spells
       out the defaults shares connections with those that do not. */
    if (t->tls_min == GAB_TLS_1_3 || t->tls_max == GAB_TLS_1_2)
        curl_easy_setopt(e, CURLOPT_SSLVERSION,
                         (t->tls_min == GAB_TLS_1_3 ? CURL_SSLVERSION_TLSv1_3 : CURL_SSLVERSION_TLSv1_2) |
                             (t->tls_max == GAB_TLS_1_2 ? CURL_SSLVERSION_MAX_TLSv1_2 : CURL_SSLVERSION_MAX_NONE));
    curl_easy_setopt(e, CURLOPT_HTTPHEADER, t->request_headers);

    if (t->ws) {
        /* no transfer timeout and no redirects; curl always uses HTTP/1.1 here */
        curl_easy_setopt(e, CURLOPT_PROTOCOLS_STR, "ws,wss");
        curl_easy_setopt(e, CURLOPT_WRITEFUNCTION, ws_on_write);
        curl_easy_setopt(e, CURLOPT_READFUNCTION, ws_on_read);
        curl_easy_setopt(e, CURLOPT_READDATA, t);
        curl_easy_setopt(e, CURLOPT_UPLOAD, 1L); /* send through ws_on_read */
        curl_easy_setopt(e, CURLOPT_WS_OPTIONS, (long)CURLWS_NOAUTOPONG);
        curl_easy_setopt(e, CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_1_1);
        curl_easy_setopt(e, CURLOPT_SOCKOPTFUNCTION, ws_on_socket);
        if (t->timeout > 0) t->ws->handshake_deadline = now_seconds() + t->timeout;
        return;
    }

    /* no CURLOPT_FOLLOWLOCATION: curl would send every custom header, an API key say,
     * to whatever origin a server redirects to. follow_redirect does it instead. */
    curl_easy_setopt(e, CURLOPT_PROTOCOLS_STR, "http,https");
    curl_easy_setopt(e, CURLOPT_WRITEFUNCTION, on_body);
    curl_easy_setopt(e, CURLOPT_ACCEPT_ENCODING, ""); /* every decoder built in */
    if (c->http_version == GAB_HTTP_1_1) {
        curl_easy_setopt(e, CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_1_1);
    } else {
        /* HTTP/3: QUIC first, TCP (HTTP/2 or 1.1) as curl's fallback race. A curl built
           without ngtcp2 and nghttp3 refuses it: then GAB_HTTP_AUTOMATIC, as documented */
        if (c->http_version == GAB_HTTP_3) {
            curl_easy_setopt(e, CURLOPT_DEBUGFUNCTION, on_debug);
            curl_easy_setopt(e, CURLOPT_DEBUGDATA, t);
            curl_easy_setopt(e, CURLOPT_VERBOSE, 1L); /* on_debug gets messages only with it */
        }
        if (c->http_version != GAB_HTTP_3 || t->tls_max == GAB_TLS_1_2 ||
            curl_easy_setopt(e, CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_3) != CURLE_OK)
            curl_easy_setopt(e, CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_2TLS);
        /* wait for a connection still in its handshake: if it turns out to be
           HTTP/2 or HTTP/3, parallel requests share it instead of opening more */
        curl_easy_setopt(e, CURLOPT_PIPEWAIT, 1L);
    }
    if (t->timeout > 0) curl_easy_setopt(e, CURLOPT_TIMEOUT_MS, (long)(t->timeout * 1000));
    t->started = now_seconds();
    t->https_only = !strncasecmp(t->url, "https:", 6);
    set_method(t);
}

/* Completes a transfer: on_complete (on_close for a WebSocket, with code) runs
 * exactly once, then it is freed. */
static void finish_with_code(gab_client *c, transfer *t, gab_error error, int code, const char *message) {
    if (error == GAB_OK && !t->ws) deliver_response(t);
    gab_metrics m;
    memset(&m, 0, sizeof m);
    if (t->easy) {
        long connects = 0;
        curl_off_t sent = 0;
        /* as curl reports them when it follows redirects: each the sum over the requests of the chain */
        m.name_lookup = t->hop_times[0] + seconds(t->easy, CURLINFO_NAMELOOKUP_TIME_T);
        m.connect = t->hop_times[1] + seconds(t->easy, CURLINFO_CONNECT_TIME_T);
        m.tls_handshake = t->hop_times[2] + seconds(t->easy, CURLINFO_APPCONNECT_TIME_T);
        m.first_byte = t->hop_times[3] + seconds(t->easy, CURLINFO_STARTTRANSFER_TIME_T);
        m.total = t->hop_times[4] + seconds(t->easy, CURLINFO_TOTAL_TIME_T);
        curl_easy_getinfo(t->easy, CURLINFO_SIZE_UPLOAD_T, &sent);
        curl_easy_getinfo(t->easy, CURLINFO_NUM_CONNECTS, &connects);
        m.bytes_sent = (uint64_t)sent;
        m.redirects = t->redirects;
        m.reused_connection = error == GAB_OK && connects == 0;
        curl_multi_remove_handle(t->ws ? c->ws_multi : c->multi, t->easy);
    }
    m.bytes_received = t->bytes_received;

    pthread_mutex_lock(&c->lock);
    remove_live(c, t);
    for (ws_socket **p = &c->sockets; t->ws && *p; p = &(*p)->next) {
        if (*p == t->ws) {
            *p = t->ws->next;
            break;
        }
    }
    pthread_mutex_unlock(&c->lock);

    for (transfer **p = &c->running; *p; p = &(*p)->next) {
        if (*p == t) {
            *p = t->next;
            break;
        }
    }
    if (t->ws) {
        if (t->ws->callbacks.on_close) t->ws->callbacks.on_close(t->ws->callbacks.context, error, code, message ? message : "");
    } else {
        if (error == GAB_OK && t->trailer_count && t->callbacks.on_trailers)
            t->callbacks.on_trailers(t->callbacks.context, t->trailers, t->trailer_count);
        if (t->callbacks.on_complete) t->callbacks.on_complete(t->callbacks.context, error, message ? message : "", &m);
    }
    transfer_free(t);
}

static void finish(gab_client *c, transfer *t, gab_error error, const char *message) {
    finish_with_code(c, t, error, 1006, message); /* 1006: a WebSocket closed abnormally */
}

static int ws_close_code(gab_client *c, ws_socket *w) {
    pthread_mutex_lock(&c->lock);
    int code = w->close_code;
    pthread_mutex_unlock(&c->lock);
    return code;
}

/* Completes a WebSocket whose transfer ended (result), whose close handshake is
 * done, or whose wait for the server's CLOSE ran out. */
static void ws_complete(gab_client *c, transfer *t, CURLcode result) {
    ws_socket *w = t->ws;
    const char *detail = t->error[0] ? t->error : curl_easy_strerror(result);
    char message[96];
    if (!w->open && w->failure == GAB_ERR_HANDSHAKE) {
        finish_with_code(c, t, GAB_ERR_HANDSHAKE, 101, w->failure_detail);
    } else if (!w->open) {
        long status = 0;
        curl_easy_getinfo(t->easy, CURLINFO_RESPONSE_CODE, &status);
        if (status > 0 && (result == CURLE_HTTP_RETURNED_ERROR || result == CURLE_OK)) {
            snprintf(message, sizeof message, "WebSocket handshake answered with HTTP %ld", status);
            finish_with_code(c, t, GAB_ERR_HANDSHAKE, (int)status, message);
        } else {
            finish(c, t, result == CURLE_OK ? GAB_ERR_PROTOCOL : map_error(result), result == CURLE_OK ? "no response" : detail);
        }
    } else if (w->failure && w->failure_code) {
        finish_with_code(c, t, w->failure, w->failure_code, w->failure_detail);
    } else if (w->failure) {
        finish(c, t, w->failure, detail);
    } else if (w->close_received) {
        finish_with_code(c, t, GAB_OK, w->peer_code, w->peer_reason);
    } else if (w->close_sent) { /* the server closed the connection, or did not answer in time */
        finish_with_code(c, t, GAB_OK, w->sent_code, "");
    } else if (ws_close_code(c, w)) { /* our CLOSE never got out in time */
        finish_with_code(c, t, GAB_OK, ws_close_code(c, w), "");
    } else if (result == CURLE_OK) {
        finish(c, t, GAB_ERR_RECEIVE, "connection closed without a close frame");
    } else {
        finish(c, t, map_error(result), detail);
    }
}


/* Timers and resumed uploads of every WebSocket. Returns how long the network
 * thread may wait for activity, in milliseconds. */
static int ws_service(gab_client *c) {
    double now = now_seconds(), next = now + 1;
    bool resumed = false;
    for (transfer *t = c->running, *following; t; t = following) {
        following = t->next;
        ws_socket *w = t->ws;
        if (!w) continue;
        pthread_mutex_lock(&c->lock);
        bool queued = w->out != NULL;
        double close_deadline = w->close_deadline;
        pthread_mutex_unlock(&c->lock);
        if (w->done || (close_deadline && now >= close_deadline)) {
            ws_complete(c, t, CURLE_OK);
            continue;
        }
        if (w->handshake_deadline && now >= w->handshake_deadline) {
            finish(c, t, GAB_ERR_TIMEOUT, "WebSocket handshake timed out");
            continue;
        }
        if (w->pong_deadline && now >= w->pong_deadline && !w->close_sent && !w->close_received) {
            char message[64];
            snprintf(message, sizeof message, "no PONG within %g s", w->ping_interval);
            finish(c, t, GAB_ERR_TIMEOUT, message);
            continue;
        }
        if (w->next_ping && now >= w->next_ping) {
            if (!w->ping_queued && !w->pong_deadline && !w->close_sent && !w->close_received) {
                frame_push(&w->urgent, &w->urgent_tail, frame_make(CURLWS_PING, NULL, 0));
                w->ping_queued = true;
            }
            w->next_ping = now + w->ping_interval;
        }
        if (w->paused && (w->urgent || w->sending_control || w->sending_message || queued)) {
            w->paused = false;
            curl_easy_pause(t->easy, CURLPAUSE_CONT);
            resumed = true;
        }
        if (close_deadline && close_deadline < next) next = close_deadline;
        if (w->handshake_deadline && w->handshake_deadline < next) next = w->handshake_deadline;
        if (w->next_ping && w->next_ping < next) next = w->next_ping;
        if (w->pong_deadline && w->pong_deadline < next) next = w->pong_deadline;
    }
    if (resumed) return 0;
    double ms = (next - now) * 1000 + 1;
    return ms < 0 ? 0 : ms > 1000 ? 1000 : (int)ms;
}

/* Resumes the requests paused in on_body whose caller asked to resume them, and those paused
 * in stream_read that have body bytes written or their end. Returns whether one was resumed. */
static bool resume_paused(gab_client *c) {
    bool resumed = false;
    for (transfer *t = c->running; t; t = t->next) {
        if (!t->recv_paused && !t->send_paused) continue;
        pthread_mutex_lock(&c->lock);
        bool recv = t->recv_paused && !t->pause_requested;
        bool send = t->send_paused && (t->stream_length > t->stream_pos || t->stream_ended);
        pthread_mutex_unlock(&c->lock);
        if (!recv && !send) continue;
        if (recv) t->recv_paused = false;
        if (send) t->send_paused = false;
        /* may pass kept data to on_body, or ask stream_read, at once */
        curl_easy_pause(t->easy, (t->recv_paused ? CURLPAUSE_RECV : 0) | (t->send_paused ? CURLPAUSE_SEND : 0));
        resumed = true;
    }
    return resumed;
}

/* GAB_HTTP_3: curl sends a request again on a new connection when the reused connection
 * it waits on turns out to be closed before any of the response arrived, but only when it
 * notices on a read. When the server closes a QUIC connection with several requests on it,
 * the first one to read the CONNECTION_CLOSE is sent again; the others meet the draining
 * connection on a write and fail with CURLE_SEND_ERROR. Sends those again too, once, on
 * the same terms. Returns whether the transfer runs again. */
static bool retry_on_new_connection(gab_client *c, transfer *t, CURLcode result) {
    if (c->http_version != GAB_HTTP_3 || result != CURLE_SEND_ERROR || t->retried) return false;
    long connects = -1, header_bytes = -1;
    curl_easy_getinfo(t->easy, CURLINFO_NUM_CONNECTS, &connects);
    curl_easy_getinfo(t->easy, CURLINFO_HEADER_SIZE, &header_bytes);
    if (connects != 0 || header_bytes != 0 || t->bytes_received || t->response_delivered) return false;
    t->retried = true;
    t->file_offset = 0;
    t->progress_sent = 0;
    if (t->has_stream) stream_rewind(t, 0);
    clear_headers(t);
    t->error[0] = '\0';
    curl_multi_remove_handle(c->multi, t->easy);
    return curl_multi_add_handle(c->multi, t->easy) == CURLM_OK;
}

/* Whether the whole HTTP/1.1 response to a body_stream request has arrived while its body is
 * still being sent: call it for a transfer that curl has not completed. curl then goes on
 * sending, and waits for a caller that may have nothing more to write until the timeout. Over
 * HTTP/2 and HTTP/3 it stops sending at the end of the response, and so does Gabriel here. Only
 * for a response with a Content-Length or without a body: curl does not tell when the last
 * chunk of a chunked one came. A gzip or deflate body cut short inside its Content-Length is
 * not noticed: curl checks that only when it completes the transfer itself. */
static bool answered_early(const transfer *t) {
    if (!t->has_stream || t->body_dropped || !t->final_head || t->redirecting || t->recv_paused) return false;
    long version = 0;
    curl_off_t length = -1, received = 0;
    curl_easy_getinfo(t->easy, CURLINFO_HTTP_VERSION, &version);
    if (version != CURL_HTTP_VERSION_1_1 && version != CURL_HTTP_VERSION_1_0) return false;
    curl_easy_getinfo(t->easy, CURLINFO_CONTENT_LENGTH_DOWNLOAD_T, &length); /* 0 for a 204 */
    curl_easy_getinfo(t->easy, CURLINFO_SIZE_DOWNLOAD_T, &received); /* before decoding, as length */
    return length >= 0 && received >= length;
}

/* Whether two absolute URLs have the same origin (RFC 6454): scheme, host and port,
 * the scheme's default port filled in, compared ignoring case. */
static bool same_origin(const char *a, const char *b) {
    static const CURLUPart parts[] = {CURLUPART_SCHEME, CURLUPART_HOST, CURLUPART_PORT};
    CURLU *ua = curl_url(), *ub = curl_url();
    bool same = curl_url_set(ua, CURLUPART_URL, a, 0) == CURLUE_OK && curl_url_set(ub, CURLUPART_URL, b, 0) == CURLUE_OK;
    for (size_t i = 0; same && i < sizeof parts / sizeof *parts; i++) {
        char *pa = NULL, *pb = NULL;
        unsigned flags = parts[i] == CURLUPART_PORT ? CURLU_DEFAULT_PORT : 0;
        same = curl_url_get(ua, parts[i], &pa, flags) == CURLUE_OK && curl_url_get(ub, parts[i], &pb, flags) == CURLUE_OK &&
               !strcasecmp(pa, pb);
        curl_free(pa);
        curl_free(pb);
    }
    curl_url_cleanup(ua);
    curl_url_cleanup(ub);
    return same;
}

/* Whether a curl header line ("Name: value", "Name;" or "Name:") has one of the names. */
static bool header_named(const char *line, const char *const *names, size_t count) {
    size_t n = strcspn(line, ":;");
    for (size_t i = 0; i < count; i++)
        if (strlen(names[i]) == n && !strncasecmp(line, names[i], n)) return true;
    return false;
}

/* The caller's headers that a request after a redirect still sends. Once the method became
 * GET, none that describes the body. Once the chain left the first request's origin, only
 * content negotiation, range, conditional and cache headers, plus Content-Type and
 * Content-Encoding while a body is sent: credentials and API keys stay with the origin the
 * caller named. curl adds User-Agent from the client's config on its own. */
static struct curl_slist *redirect_headers(const transfer *t) {
    static const char *const body_headers[] = {"Content-Type", "Content-Encoding", "Content-Language",
                                               "Content-Location", "Content-Length", "Transfer-Encoding"};
    /* the last two only while a body is sent */
    static const char *const safe[] = {"Accept", "Accept-Language", "Content-Language", "Range", "If-Range",
                                       "If-None-Match", "If-Modified-Since", "If-Match", "If-Unmodified-Since",
                                       "Last-Event-ID", "Cache-Control", "Content-Type", "Content-Encoding"};
    size_t safe_count = sizeof safe / sizeof *safe - (sends_body(t) ? 0 : 2);
    struct curl_slist *list = NULL;
    for (const struct curl_slist *h = t->request_headers; h; h = h->next) {
        if (!strcmp(h->data, "Expect:")) { /* ours, for a body_stream: no Expect: 100-continue */
            list = curl_slist_append(list, h->data);
            continue;
        }
        if (t->body_dropped && header_named(h->data, body_headers, sizeof body_headers / sizeof *body_headers)) continue;
        if (t->cross_origin && !header_named(h->data, safe, safe_count)) continue;
        list = curl_slist_append(list, h->data);
    }
    return list;
}

/* The absolute URL the latest response's Location points to, to be freed, or NULL when it is
 * not a valid http or https URL. Resolved as curl does when it follows a redirect itself;
 * CURLINFO_REDIRECT_URL is not used, because curl leaves it unset when the transfer ended
 * on a redirect body cut off or not decoded. */
static char *redirect_target(const transfer *t) {
    const char *location = NULL;
    for (size_t i = 0; i < t->header_count && !location; i++)
        if (!strcasecmp(t->headers[i].name, "Location")) location = t->headers[i].value;
    if (!location) return NULL;
    CURLU *u = curl_url();
    char *full = NULL, *result = NULL;
    if (curl_url_set(u, CURLUPART_URL, t->url, 0) == CURLUE_OK &&
        curl_url_set(u, CURLUPART_URL, location, CURLU_URLENCODE | CURLU_ALLOW_SPACE) == CURLUE_OK &&
        /* a relative Location keeps the base's user and password: never pass them on (as curl) */
        curl_url_set(u, CURLUPART_USER, NULL, 0) == CURLUE_OK && curl_url_set(u, CURLUPART_PASSWORD, NULL, 0) == CURLUE_OK &&
        curl_url_get(u, CURLUPART_URL, &full, 0) == CURLUE_OK)
        result = checked_url(full, false);
    curl_free(full);
    curl_url_cleanup(u);
    return result;
}

/* Follows the redirect t just received (t->redirecting, its body read and dropped): sends the
 * request again to the new URL on the same easy handle, or finishes t. curl does not follow
 * redirects itself (no CURLOPT_FOLLOWLOCATION), because it would send every custom header to
 * any origin. Method and body follow the browser rules (Fetch, "HTTP-redirect fetch"): 301
 * and 302 turn POST into GET, 303 turns every method but GET and HEAD into GET, both without
 * the body; every other redirect sends the same method and body again. */
static void follow_redirect(gab_client *c, transfer *t) {
    CURL *e = t->easy;
    char message[96];
    long status = 0;
    curl_easy_getinfo(e, CURLINFO_RESPONSE_CODE, &status);
    if (t->redirects >= t->max_redirects) {
        snprintf(message, sizeof message, "Maximum (%u) redirects followed", t->max_redirects);
        finish(c, t, GAB_ERR_TOO_MANY_REDIRECTS, message);
        return;
    }
    char *url = redirect_target(t);
    if (!url || (t->https_only && strncasecmp(url, "https:", 6))) {
        /* from https never to http, not even to the same host: the request would go out unencrypted */
        const char *problem = url ? "redirect from https to http refused" : "redirect to a URL that is not valid http or https";
        free(url);
        finish(c, t, GAB_ERR_PROTOCOL, problem);
        return;
    }
    double left = t->timeout > 0 ? t->timeout - (now_seconds() - t->started) : 0;
    if (t->timeout > 0 && left <= 0) {
        free(url);
        snprintf(message, sizeof message, "Operation timed out after %.0f milliseconds with redirects", t->timeout * 1000);
        finish(c, t, GAB_ERR_TIMEOUT, message);
        return;
    }

    static const CURLINFO times[] = {CURLINFO_NAMELOOKUP_TIME_T, CURLINFO_CONNECT_TIME_T, CURLINFO_APPCONNECT_TIME_T,
                                     CURLINFO_STARTTRANSFER_TIME_T, CURLINFO_TOTAL_TIME_T};
    for (size_t i = 0; i < 5; i++) t->hop_times[i] += seconds(e, times[i]);
    t->redirects++;
    if (!same_origin(t->url, url)) t->cross_origin = true; /* and stays so, also back on the first origin */
    bool to_get = ((status == 301 || status == 302) && !strcmp(t->method, "POST")) ||
                  (status == 303 && strcmp(t->method, "GET") && strcmp(t->method, "HEAD"));

    curl_multi_remove_handle(c->multi, e);
    free(t->url);
    t->url = url;
    curl_easy_setopt(e, CURLOPT_URL, url);
    if (to_get) {
        free(t->method);
        t->method = strdup("GET");
        t->has_body = false; /* t->body stays allocated until t is freed */
        t->body_dropped = true;
        if (t->has_stream) { /* the caller may still write: drop it, with trailers it gave */
            pthread_mutex_lock(&c->lock);
            t->stream_dropped = true;
            curl_slist_free_all(t->stream_trailers);
            t->stream_trailers = NULL;
            pthread_mutex_unlock(&c->lock);
        }
        curl_easy_setopt(e, CURLOPT_CUSTOMREQUEST, NULL);
        curl_easy_setopt(e, CURLOPT_POSTFIELDS, NULL);
        curl_easy_setopt(e, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)-1);
        curl_easy_setopt(e, CURLOPT_HTTPGET, 1L);
    }
    t->file_offset = 0; /* a body sent again is sent from its start */
    t->progress_sent = 0;
    if (t->has_stream && !t->body_dropped) stream_rewind(t, 0);
    if (t->cross_origin || t->body_dropped) {
        struct curl_slist *list = redirect_headers(t);
        curl_easy_setopt(e, CURLOPT_HTTPHEADER, list);
        curl_slist_free_all(t->hop_headers);
        t->hop_headers = list;
    }
    if (t->timeout > 0) curl_easy_setopt(e, CURLOPT_TIMEOUT_MS, left * 1000 < 1 ? 1L : (long)(left * 1000));
    t->redirecting = false;
    t->final_head = false;
    t->error[0] = '\0';
    clear_headers(t);
    if (curl_multi_add_handle(c->multi, e) != CURLM_OK) finish(c, t, GAB_ERR_INTERNAL, "could not add transfer");
}

static transfer *find_running(gab_client *c, gab_task id) {
    for (transfer *t = c->running; t; t = t->next)
        if (t->id == id) return t;
    return NULL;
}

/* ---- network thread --------------------------------------------------------- */

/* Frees a multi handle without waiting for its resolver threads. curl_multi_cleanup joins
 * them, and a getaddrinfo on a network that is gone can hang for a long time, holding up
 * the network thread. With CURLMOPT_QUICK_EXIT curl detaches them instead: each one frees
 * its own state when getaddrinfo returns, and touches nothing of the multi. */
static void multi_cleanup_now(CURLM *m) {
    if (!m) return;
    curl_multi_setopt(m, CURLMOPT_QUICK_EXIT, 1L);
    curl_multi_cleanup(m);
}

/* Does not wait for resolver threads either, so gab_client_destroy (often on the main
 * thread) cannot block on a getaddrinfo: the detached threads free themselves. */
static void client_free(gab_client *c) {
    multi_cleanup_now(c->multi);
    multi_cleanup_now(c->ws_multi);
    pthread_mutex_destroy(&c->lock);
    free(c->live);
    free(c->cancels);
    free(c->wait_fds);
    free(c->user_agent);
    free(c->ca_file);
    free(c->pin);
    free(c);
}

static CURLM *http_multi(const gab_client *c) {
    CURLM *m = curl_multi_init();
    if (m) curl_multi_setopt(m, CURLMOPT_MAX_HOST_CONNECTIONS, c->max_connections_per_host);
    return m;
}

/* Fails every running request and WebSocket, then closes every connection by replacing
 * both multi handles (curl cannot close only its idle connections). Other threads call
 * curl_multi_wakeup(c->multi) only with the lock held, so the swap is safe. */
static void reset_connections(gab_client *c) {
    while (c->running) finish_with_code(c, c->running, GAB_ERR_RECEIVE, 1006, "the network changed");
    CURLM *fresh = http_multi(c); /* NULL only out of memory: then the old connections stay */
    if (fresh) {
        pthread_mutex_lock(&c->lock);
        CURLM *old = c->multi;
        c->multi = fresh;
        /* a request queued since this loop took the queue woke the old multi: wake the new one */
        curl_multi_wakeup(fresh);
        pthread_mutex_unlock(&c->lock);
        multi_cleanup_now(old);
    }
    multi_cleanup_now(c->ws_multi); /* made again for the next WebSocket */
    c->ws_multi = NULL;
}

static void *network_main(void *arg) {
    gab_client *c = arg;
    for (;;) {
        pthread_mutex_lock(&c->lock);
        transfer *queued = c->queued;
        c->queued = NULL;
        size_t cancel_count = c->cancel_count;
        gab_task *cancels = NULL;
        if (cancel_count) {
            cancels = malloc(cancel_count * sizeof *cancels);
            memcpy(cancels, c->cancels, cancel_count * sizeof *cancels);
            c->cancel_count = 0;
        }
        bool stopping = c->stopping;
        bool reset = c->reset_requested && !stopping;
        c->reset_requested = false;
        pthread_mutex_unlock(&c->lock);
        /* before the queued requests are added: they go out on the new network */
        if (reset) reset_connections(c);

        /* queued is newest first; add oldest first */
        transfer *ordered = NULL;
        while (queued) {
            transfer *next = queued->next;
            queued->next = ordered;
            ordered = queued;
            queued = next;
        }
        while (ordered) {
            transfer *t = ordered;
            ordered = t->next;
            configure(c, t);
            t->next = c->running;
            c->running = t;
            if (t->ws && !c->ws_multi) c->ws_multi = curl_multi_init();
            if (curl_multi_add_handle(t->ws ? c->ws_multi : c->multi, t->easy) != CURLM_OK)
                finish(c, t, GAB_ERR_INTERNAL, "could not add transfer");
        }
        for (size_t i = 0; i < cancel_count; i++) {
            transfer *t = find_running(c, cancels[i]);
            if (t) finish(c, t, GAB_ERR_CANCELLED, "cancelled");
        }
        free(cancels);

        if (stopping) {
            while (c->running) finish(c, c->running, GAB_ERR_CANCELLED, "client destroyed");
            break;
        }

        CURLM *multis[2] = {c->multi, c->ws_multi};
        for (int i = 0; i < 2 && multis[i]; i++) {
            int still_running = 0;
            curl_multi_perform(multis[i], &still_running);
            CURLMsg *msg;
            int left;
            while ((msg = curl_multi_info_read(multis[i], &left))) {
                if (msg->msg != CURLMSG_DONE) continue;
                transfer *t = NULL;
                curl_easy_getinfo(msg->easy_handle, CURLINFO_PRIVATE, (char **)&t);
                CURLcode result = msg->data.result;
                if (t->ws) {
                    ws_complete(c, t, result);
                } else if (t->redirecting && (result == CURLE_OK || result == CURLE_WRITE_ERROR ||
                                              result == CURLE_BAD_CONTENT_ENCODING)) {
                    /* a redirect body cut off by on_body, or that does not decode, does not matter */
                    follow_redirect(c, t);
                } else if (retry_on_new_connection(c, t, result)) {
                    continue;
                } else {
                    /* with GAB_HTTP_3 curl returns the QUIC attempt's error (timeout, refused,
                       send error) when both attempts failed; one that failed on trust says more */
                    if (result == CURLE_ABORTED_BY_CALLBACK && t->file_error[0])
                        finish(c, t, GAB_ERR_INTERNAL, t->file_error);
                    else if (result == CURLE_OK && t->has_stream && stream_trailers_lost(t))
                        finish(c, t, GAB_ERR_SEND, "trailers not sent: only a chunked HTTP/1.1 body can carry them");
                    else if (result != CURLE_OK && !t->response_delivered && t->trust_failure[0])
                        finish(c, t, GAB_ERR_TLS, t->trust_failure);
                    else
                        finish(c, t, map_error(result), result == CURLE_OK ? "" : (t->error[0] ? t->error : curl_easy_strerror(result)));
                }
            }
        }
        for (transfer *t = c->running, *next; t; t = next) {
            next = t->next;
            if (answered_early(t)) finish(c, t, GAB_OK, ""); /* closes the connection */
        }
        /* GAB_HTTP_3: curl keeps racing QUIC after the TCP attempt failed, until QUIC fails
           too or the connect timeout ends it. A certificate or pin that is not trusted fails
           on QUIC as well (same host, same certificate), so end the request now. */
        if (c->http_version == GAB_HTTP_3) {
            for (transfer *t = c->running, *next; t; t = next) {
                next = t->next;
                if (!t->ws && !t->response_delivered && t->trust_failure[0]) finish(c, t, GAB_ERR_TLS, t->trust_failure);
            }
        }
        /* wait on the HTTP multi, with the WebSocket multi's sockets and timer added */
        int timeout = ws_service(c);
        if (resume_paused(c)) timeout = 0;
        long ws_timeout = -1;
        unsigned int fd_count = 0;
        if (c->ws_multi) {
            curl_multi_timeout(c->ws_multi, &ws_timeout);
            if (ws_timeout >= 0 && ws_timeout < timeout) timeout = (int)ws_timeout;
            curl_multi_waitfds(c->ws_multi, NULL, 0, &fd_count);
        }
        if (fd_count > c->wait_cap) {
            c->wait_cap = fd_count * 2;
            c->wait_fds = realloc(c->wait_fds, c->wait_cap * sizeof *c->wait_fds);
        }
        if (fd_count && curl_multi_waitfds(c->ws_multi, c->wait_fds, c->wait_cap, &fd_count) != CURLM_OK) fd_count = 0;
        curl_multi_poll(c->multi, c->wait_fds, fd_count, timeout, NULL);
    }

    pthread_mutex_lock(&c->lock);
    bool detach = c->detach_on_exit;
    pthread_mutex_unlock(&c->lock);
    if (detach) client_free(c);
    return NULL;
}

/* ---- public API --------------------------------------------------------------- */

/* Whether s can be a header value (RFC 9110 5.5): no control character but HTAB. CR or LF
 * would end the header line and start another one (injection). */
static bool is_field_value(const char *s) {
    for (; *s; s++) {
        unsigned char ch = (unsigned char)*s;
        if ((ch < 0x20 && ch != '\t') || ch == 0x7F) return false;
    }
    return true;
}

gab_client *gab_client_create(const gab_config *config) {
    pthread_once(&global_once, global_init);
    gab_config cfg = config ? *config : gab_config_default();
    if (cfg.user_agent && !is_field_value(cfg.user_agent)) return NULL;
    gab_client *c = calloc(1, sizeof *c);
    c->max_connections_per_host = (long)(cfg.max_connections_per_host ? cfg.max_connections_per_host : 6);
    c->multi = http_multi(c);
    if (!c->multi) {
        free(c);
        return NULL;
    }
    char agent[64];
    snprintf(agent, sizeof agent, "Gabriel/%s", GAB_VERSION);
    c->user_agent = strdup(cfg.user_agent ? cfg.user_agent : agent);
    c->ca_file = dup_or_null(cfg.ca_file);
    c->pin = dup_or_null(cfg.pinned_public_key);
    c->connect_timeout = cfg.connect_timeout > 0 ? cfg.connect_timeout : 15;
    c->ws_ping_interval = cfg.ws_ping_interval > 0 ? cfg.ws_ping_interval : 0;
    c->http_version = cfg.http_version == GAB_HTTP_1_1 || cfg.http_version == GAB_HTTP_3 ? cfg.http_version
                                                                                          : GAB_HTTP_AUTOMATIC;
    pthread_mutex_init(&c->lock, NULL);
    if (pthread_create(&c->thread, NULL, network_main, c) != 0) {
        client_free(c);
        return NULL;
    }
    return c;
}

void gab_client_destroy(gab_client *c) {
    if (!c) return;
    bool own_thread = pthread_equal(pthread_self(), c->thread);
    pthread_mutex_lock(&c->lock);
    c->stopping = true;
    c->detach_on_exit = own_thread;
    if (!own_thread) curl_multi_wakeup(c->multi);
    pthread_mutex_unlock(&c->lock);
    if (own_thread) { /* called from a callback: the thread cleans up after itself */
        pthread_detach(c->thread);
        return;
    }
    pthread_join(c->thread, NULL);
    client_free(c);
}

/* Whether s is an HTTP token (RFC 9110 5.6.2): a method or a header name. */
static bool is_token(const char *s) {
    if (!s || !*s) return false;
    for (; *s; s++) {
        unsigned char ch = (unsigned char)*s;
        if (ch <= 0x20 || ch >= 0x7F || strchr("\"(),/:;<=>?@[\\]{}", ch)) return false;
    }
    return true;
}

/* Whether a header must not be sent empty: next to curl's own Content-Length, an empty
 * Content-Length or Transfer-Encoding leaves the body's framing to each reader (request
 * smuggling), and an empty Host breaks the request. */
static bool needs_value(const gab_header *h) {
    return !h->value[strspn(h->value, " \t")] &&
           (!strcasecmp(h->name, "Host") || !strcasecmp(h->name, "Content-Length") ||
            !strcasecmp(h->name, "Transfer-Encoding"));
}

/* Whether the request's headers can be sent as they are: names are tokens, values field values,
 * and Host, Content-Length and Transfer-Encoding not blank. */
static bool headers_valid(const gab_request *request) {
    if (request->header_count && !request->headers) return false;
    for (size_t i = 0; i < request->header_count; i++) {
        const gab_header *h = &request->headers[i];
        if (!h->name || !h->value) continue; /* skipped by header_list */
        if (!is_token(h->name) || !is_field_value(h->value) || needs_value(h)) return false;
    }
    return true;
}

/* Request headers as a curl list; *has_content_type tells whether one names Content-Type. */
static struct curl_slist *header_list(const gab_request *request, bool *has_content_type, const char *skip) {
    struct curl_slist *list = NULL;
    for (size_t i = 0; i < request->header_count; i++) {
        const gab_header *h = &request->headers[i];
        if (!h->name || !h->value || (skip && !strcasecmp(h->name, skip))) continue;
        if (!strcasecmp(h->name, "Content-Type")) *has_content_type = true;
        size_t n = strlen(h->name) + strlen(h->value) + 3;
        char *line = malloc(n);
        /* "Name:" with only blanks after it would make curl remove the header (and leave out its
         * own header of that name); "Name;" sends it empty, which is the same value once trimmed */
        if (h->value[strspn(h->value, " \t")]) snprintf(line, n, "%s: %s", h->name, h->value);
        else snprintf(line, n, "%s;", h->name);
        list = curl_slist_append(list, line);
        free(line);
    }
    return list;
}

static bool has_header(const gab_request *request, const char *name) {
    for (size_t i = 0; i < request->header_count; i++)
        if (request->headers[i].name && request->headers[i].value && !strcasecmp(request->headers[i].name, name))
            return true;
    return false;
}

/* Whether the caller's headers leave the framing of a body_stream body to curl, which sends a
 * Content-Length or chunks. curl sends a caller's Content-Length next to its own chunks, or in
 * place of the real length: the server then reads the body's end in the wrong place (request
 * smuggling). So no Transfer-Encoding, and a Content-Length only when it is body_length. */
static bool stream_framing_valid(const gab_request *request) {
    bool seen = false;
    for (size_t i = 0; i < request->header_count; i++) {
        const gab_header *h = &request->headers[i];
        if (!h->name || !h->value) continue; /* skipped by header_list */
        if (!strcasecmp(h->name, "Transfer-Encoding")) return false;
        if (strcasecmp(h->name, "Content-Length")) continue;
        char length[24];
        snprintf(length, sizeof length, "%zu", request->body_length);
        const char *v = h->value + strspn(h->value, " \t");
        size_t n = strcspn(v, " \t");
        if (seen || !request->body_length || n != strlen(length) || strncmp(v, length, n) || v[n + strspn(v + n, " \t")])
            return false;
        seen = true;
    }
    return true;
}

/* Whether a file's data is not on the device, as for an iCloud file not downloaded yet. */
static bool stat_dataless(const struct stat *st) {
#ifdef SF_DATALESS
    return (st->st_flags & SF_DATALESS) != 0;
#else
    (void)st;
    return false;
#endif
}

static bool is_dataless(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && stat_dataless(&st);
}

/* Hands a new transfer to the network thread; returns its id, or 0 when the client is stopping. */
static gab_task enqueue(gab_client *c, transfer *t) {
    pthread_mutex_lock(&c->lock);
    if (c->stopping) {
        pthread_mutex_unlock(&c->lock);
        transfer_free(t);
        return 0;
    }
    t->id = ++c->next_id;
    t->client = c;
    t->next = c->queued;
    c->queued = t;
    push_live(c, t);
    if (t->ws) {
        t->ws->id = t->id;
        t->ws->next = c->sockets;
        c->sockets = t->ws;
    }
    gab_task id = t->id;
    curl_multi_wakeup(c->multi);
    pthread_mutex_unlock(&c->lock);
    return id;
}

gab_task gab_client_start(gab_client *c, const gab_request *request, const gab_callbacks *callbacks) {
    if (!c || !request || !callbacks || !headers_valid(request)) return 0;
    if (request->method && *request->method && !is_token(request->method)) return 0;
    if ((unsigned)request->tls_min > GAB_TLS_1_3 || (unsigned)request->tls_max > GAB_TLS_1_3 ||
        (request->tls_max && request->tls_min > request->tls_max))
        return 0;
    char *url = checked_url(request->url, false);
    if (!url) return 0;

    transfer *t = calloc(1, sizeof *t);
    t->method = strdup(request->method && *request->method ? request->method : "GET");
    t->url = url;
    t->timeout = request->timeout;
    t->max_redirects = request->max_redirects;
    t->tls_min = request->tls_min;
    t->tls_max = request->tls_max;
    t->callbacks = *callbacks;
    t->wanted = NO_OFFSET;
    if (request->body_stream) {
        bool head = request->method && !strcmp(request->method, "HEAD");
        if (request->body || request->body_file || head || !callbacks->on_body_wanted ||
            !stream_framing_valid(request)) {
            transfer_free(t);
            return 0;
        }
        t->has_body = t->has_stream = true;
        t->body_length = request->body_length;
    } else if (request->body_file) {
        struct stat st;
        /* O_NONBLOCK: opening a FIFO would wait for a writer; only regular files are sent.
           A dataless file (an iCloud placeholder) is refused before it is opened: the network
           thread reads it, and a read that waits for a download would hold up every transfer */
        bool head = request->method && !strcmp(request->method, "HEAD");
        int fd = request->body || head || is_dataless(request->body_file)
                     ? -1
                     : open(request->body_file, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
        if (fd < 0 || fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || (uintmax_t)st.st_size > SIZE_MAX ||
            stat_dataless(&st)) {
            if (fd >= 0) close(fd);
            transfer_free(t);
            return 0;
        }
        t->has_body = t->has_file = true;
        t->body_fd = fd;
        t->body_length = (size_t)st.st_size;
    } else if (request->body) {
        t->has_body = true;
        t->body_length = request->body_length;
        t->body = malloc(request->body_length ? request->body_length : 1);
        memcpy(t->body, request->body, request->body_length);
    }
    bool has_content_type = false;
    t->request_headers = header_list(request, &has_content_type, NULL);
    /* curl would otherwise label every body application/x-www-form-urlencoded */
    if ((t->has_body || !strcmp(t->method, "POST")) && !has_content_type)
        t->request_headers = curl_slist_append(t->request_headers, "Content-Type:");
    /* the body may depend on the response (a bidirectional stream): do not wait for a 100 */
    if (t->has_stream && !has_header(request, "Expect"))
        t->request_headers = curl_slist_append(t->request_headers, "Expect:");
    return enqueue(c, t);
}

bool gab_client_cancel(gab_client *c, gab_task task) {
    if (!c || !task) return false;
    pthread_mutex_lock(&c->lock);
    bool live = find_live(c, task) != NULL;
    if (live) {
        push_id(&c->cancels, &c->cancel_count, &c->cancel_cap, task);
        curl_multi_wakeup(c->multi);
    }
    pthread_mutex_unlock(&c->lock);
    return live;
}

/* The body_stream request task, with the client lock held; NULL when there is none. */
static transfer *find_stream(gab_client *c, gab_task task) {
    transfer *t = task ? find_live(c, task) : NULL;
    return t && t->has_stream ? t : NULL;
}

/* Where the next byte written must go in the body; with the client lock held. */
static uint64_t stream_end(const transfer *t) { return t->stream_offset + (t->stream_length - t->stream_pos); }

bool gab_client_write_body(gab_client *c, gab_task task, uint64_t offset, const void *data, size_t length) {
    if (!c || (!data && length)) return false;
    pthread_mutex_lock(&c->lock);
    transfer *t = find_stream(c, task);
    bool ok = t && (t->stream_dropped || (!t->stream_ended && offset <= stream_end(t)));
    uint64_t skip = ok && !t->stream_dropped ? stream_end(t) - offset : length; /* bytes curl has already */
    if (skip < length) {
        size_t n = length - (size_t)skip;
        ok = !t->body_length || stream_end(t) + n <= t->body_length;
        if (ok) {
            if (t->stream_length + n > t->stream_cap) {
                memmove(t->stream, t->stream + t->stream_pos, t->stream_length - t->stream_pos);
                t->stream_length -= t->stream_pos;
                t->stream_pos = 0;
                if (t->stream_length + n > t->stream_cap) {
                    t->stream_cap = t->stream_length + n;
                    t->stream = realloc(t->stream, t->stream_cap);
                }
            }
            memcpy(t->stream + t->stream_length, (const unsigned char *)data + skip, n);
            t->stream_length += n;
            curl_multi_wakeup(c->multi);
        }
    }
    pthread_mutex_unlock(&c->lock);
    return ok;
}

bool gab_client_end_body(gab_client *c, gab_task task, uint64_t offset, const gab_header *trailers, size_t trailer_count) {
    if (!c || (trailer_count && !trailers)) return false;
    for (size_t i = 0; i < trailer_count; i++) {
        const gab_header *h = &trailers[i];
        if (!h->name || !h->value || !is_token(h->name) || !is_field_value(h->value)) return false;
    }
    struct curl_slist *list = NULL;
    for (size_t i = 0; i < trailer_count; i++) {
        size_t n = strlen(trailers[i].name) + strlen(trailers[i].value) + 3;
        char *line = malloc(n);
        snprintf(line, n, "%s: %s", trailers[i].name, trailers[i].value); /* curl wants ": " */
        list = curl_slist_append(list, line);
        free(line);
    }
    pthread_mutex_lock(&c->lock);
    transfer *t = find_stream(c, task);
    bool ok = t && (t->stream_dropped || (!t->stream_ended && offset == stream_end(t) &&
                                          (t->body_length ? offset == t->body_length && !trailer_count : true)));
    if (ok && !t->stream_dropped) {
        t->stream_ended = true;
        t->stream_trailers = list;
        list = NULL;
        curl_multi_wakeup(c->multi);
    }
    pthread_mutex_unlock(&c->lock);
    curl_slist_free_all(list);
    return ok;
}

bool gab_client_pause_response(gab_client *c, gab_task task, bool paused) {
    if (!c || !task) return false;
    pthread_mutex_lock(&c->lock);
    transfer *t = find_live(c, task);
    bool ok = t && !t->ws;
    if (ok) {
        t->pause_requested = paused;
        if (!paused) curl_multi_wakeup(c->multi);
    }
    pthread_mutex_unlock(&c->lock);
    return ok;
}

void gab_client_reset_connections(gab_client *c) {
    if (!c) return;
    pthread_mutex_lock(&c->lock);
    if (!c->stopping) {
        c->reset_requested = true;
        curl_multi_wakeup(c->multi);
    }
    pthread_mutex_unlock(&c->lock);
}


/* ---- WebSockets ----------------------------------------------------------------- */

gab_task gab_ws_open(gab_client *c, const gab_request *request, const gab_ws_callbacks *callbacks) {
    if (!c || !request || !callbacks || request->body_file || !headers_valid(request)) return 0;
    char *url = checked_url(request->url, true);
    if (!url) return 0;
    transfer *t = calloc(1, sizeof *t);
    t->method = strdup("GET");
    t->url = url;
    t->timeout = request->timeout;
    bool has_content_type = false;
    t->ws = calloc(1, sizeof *t->ws);
    /* our own key, so that the answer can be checked (curl does not check it) */
    unsigned char nonce[16], digest[SHA_DIGEST_LENGTH];
    char key[32], line[64], text[96];
    if (RAND_bytes(nonce, sizeof nonce) != 1) {
        free(t->ws);
        t->ws = NULL;
        transfer_free(t);
        return 0;
    }
    EVP_EncodeBlock((unsigned char *)key, nonce, sizeof nonce);
    snprintf(text, sizeof text, "%s258EAFA5-E914-47DA-95CA-C5AB0DC85B11", key);
    SHA1((const unsigned char *)text, strlen(text), digest);
    EVP_EncodeBlock((unsigned char *)t->ws->accept, digest, sizeof digest);
    snprintf(line, sizeof line, "Sec-WebSocket-Key: %s", key);
    t->request_headers = curl_slist_append(header_list(request, &has_content_type, "Sec-WebSocket-Key"), line);
    t->ws->callbacks = *callbacks;
    t->ws->client = c;
    t->ws->ping_interval = c->ws_ping_interval;
    return enqueue(c, t);
}

/* Appends a frame to a live socket's queue; closing marks it as the last one. Takes f. */
static bool ws_enqueue(gab_client *c, gab_task id, ws_frame *f, bool closing) {
    pthread_mutex_lock(&c->lock);
    ws_socket *w = c->sockets;
    while (w && w->id != id) w = w->next;
    bool ok = w && !w->closing && !c->stopping;
    if (ok) {
        frame_push(&w->out, &w->out_tail, f);
        if (closing) ws_mark_closing(w, f->length >= 2 ? (f->data[0] << 8 | f->data[1]) : 0);
        curl_multi_wakeup(c->multi);
    }
    pthread_mutex_unlock(&c->lock);
    if (!ok) free(f);
    return ok;
}

bool gab_ws_send(gab_client *c, gab_task ws, gab_ws_type type, const void *data, size_t length) {
    if (!c || !ws || (type != GAB_WS_TEXT && type != GAB_WS_BINARY) || (!data && length)) return false;
    return ws_enqueue(c, ws, frame_make(type == GAB_WS_TEXT ? CURLWS_TEXT : CURLWS_BINARY, data, length), false);
}

bool gab_ws_close(gab_client *c, gab_task ws, int code, const char *reason) {
    if (!code) code = 1000;
    if (!c || !ws || !close_code_valid(code)) return false;
    return ws_enqueue(c, ws, close_frame(code, reason), true);
}
