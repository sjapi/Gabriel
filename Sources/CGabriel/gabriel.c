/*
 * Gabriel implementation: one network thread per client drives all transfers
 * through libcurl's multi interface (curl_multi_perform + curl_multi_poll).
 * Other threads only touch the client under `lock`: they queue new transfers
 * and cancellation requests, then wake the network thread with
 * curl_multi_wakeup.
 */
#include "gabriel.h"

#include <curl/curl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#define GAB_VERSION "0.1.0"

typedef struct transfer {
    struct transfer *next;
    gab_task id;
    CURL *easy;
    struct curl_slist *request_headers;
    char *method, *url;
    void *body;
    size_t body_length;
    bool has_body;
    double timeout;
    uint32_t max_redirects;
    gab_callbacks callbacks;

    gab_header *headers;            /* of the latest response head */
    size_t header_count, header_cap;
    bool response_delivered;
    uint64_t bytes_received;
    char error[CURL_ERROR_SIZE];
} transfer;

struct gab_client {
    CURLM *multi;
    pthread_t thread;
    pthread_mutex_t lock;

    /* guarded by lock */
    transfer *queued;              /* started, not yet seen by the network thread (newest first) */
    gab_task *live;                 /* ids that have not completed yet */
    size_t live_count, live_cap;
    gab_task *cancels;
    size_t cancel_count, cancel_cap;
    gab_task next_id;
    bool stopping;
    bool detach_on_exit;           /* destroyed from its own network thread */

    /* network thread only */
    transfer *running;

    /* immutable after create */
    char *user_agent, *ca_file, *pin;
    double connect_timeout;
    gab_http_version http_version;
};

/* ---- small helpers -------------------------------------------------------- */

static char *dup_or_null(const char *s) { return s ? strdup(s) : NULL; }

static void push_id(gab_task **list, size_t *count, size_t *cap, gab_task id) {
    if (*count == *cap) {
        *cap = *cap ? *cap * 2 : 16;
        *list = realloc(*list, *cap * sizeof **list);
    }
    (*list)[(*count)++] = id;
}

static bool remove_id(gab_task *list, size_t *count, gab_task id) {
    for (size_t i = 0; i < *count; i++) {
        if (list[i] == id) {
            list[i] = list[--*count];
            return true;
        }
    }
    return false;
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
    }
    return "unknown";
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
    case CURLE_HTTP2_STREAM: return GAB_ERR_PROTOCOL;
    case CURLE_ABORTED_BY_CALLBACK: return GAB_ERR_CANCELLED;
    default: return GAB_ERR_INTERNAL;
    }
}

/* Only absolute http:// and https:// URLs are accepted. */
static bool valid_url(const char *url) {
    if (!url || !*url) return false;
    CURLU *u = curl_url();
    char *scheme = NULL;
    bool ok = curl_url_set(u, CURLUPART_URL, url, 0) == CURLUE_OK &&
              curl_url_get(u, CURLUPART_SCHEME, &scheme, 0) == CURLUE_OK &&
              (!strcasecmp(scheme, "http") || !strcasecmp(scheme, "https"));
    curl_free(scheme);
    curl_url_cleanup(u);
    return ok;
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

static void clear_headers(transfer *t) {
    for (size_t i = 0; i < t->header_count; i++) {
        free((char *)t->headers[i].name);
        free((char *)t->headers[i].value);
    }
    t->header_count = 0;
}

static void transfer_free(transfer *t) {
    if (t->easy) curl_easy_cleanup(t->easy);
    curl_slist_free_all(t->request_headers);
    clear_headers(t);
    free(t->headers);
    free(t->method);
    free(t->url);
    free(t->body);
    free(t);
}

static void deliver_response(transfer *t) {
    if (t->response_delivered) return;
    t->response_delivered = true;
    if (!t->callbacks.on_response) return;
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
    t->callbacks.on_response(t->callbacks.context, &r);
}

static size_t on_header(char *line, size_t size, size_t count, void *user) {
    transfer *t = user;
    size_t len = size * count;
    if (len >= 5 && !strncmp(line, "HTTP/", 5)) { /* a new response head starts (redirect, 100-continue) */
        clear_headers(t);
        return len;
    }
    char *colon = memchr(line, ':', len);
    if (!colon) return len;
    const char *v = colon + 1, *end = line + len;
    while (v < end && (*v == ' ' || *v == '\t')) v++;
    while (end > v && (end[-1] == '\r' || end[-1] == '\n' || end[-1] == ' ')) end--;
    if (t->header_count == t->header_cap) {
        t->header_cap = t->header_cap ? t->header_cap * 2 : 16;
        t->headers = realloc(t->headers, t->header_cap * sizeof *t->headers);
    }
    t->headers[t->header_count++] = (gab_header){strndup(line, (size_t)(colon - line)), strndup(v, (size_t)(end - v))};
    return len;
}

static size_t on_body(char *data, size_t size, size_t count, void *user) {
    transfer *t = user;
    size_t len = size * count;
    deliver_response(t);
    t->bytes_received += len;
    if (t->callbacks.on_data && len) t->callbacks.on_data(t->callbacks.context, data, len);
    return len;
}

static double seconds(CURL *easy, CURLINFO info) {
    curl_off_t us = 0;
    curl_easy_getinfo(easy, info, &us);
    return (double)us / 1e6;
}

static void configure(gab_client *c, transfer *t) {
    CURL *e = t->easy = curl_easy_init();
    curl_easy_setopt(e, CURLOPT_PRIVATE, t);
    curl_easy_setopt(e, CURLOPT_URL, t->url);
    curl_easy_setopt(e, CURLOPT_PROTOCOLS_STR, "http,https");
    curl_easy_setopt(e, CURLOPT_REDIR_PROTOCOLS_STR, "http,https");
    curl_easy_setopt(e, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(e, CURLOPT_TCP_KEEPALIVE, 1L);
    curl_easy_setopt(e, CURLOPT_ERRORBUFFER, t->error);
    curl_easy_setopt(e, CURLOPT_HEADERFUNCTION, on_header);
    curl_easy_setopt(e, CURLOPT_HEADERDATA, t);
    curl_easy_setopt(e, CURLOPT_WRITEFUNCTION, on_body);
    curl_easy_setopt(e, CURLOPT_WRITEDATA, t);
    curl_easy_setopt(e, CURLOPT_ACCEPT_ENCODING, ""); /* every decoder built in */
    curl_easy_setopt(e, CURLOPT_USERAGENT, c->user_agent);
    curl_easy_setopt(e, CURLOPT_CONNECTTIMEOUT_MS, (long)(c->connect_timeout * 1000));
    if (c->http_version == GAB_HTTP_1_1) {
        curl_easy_setopt(e, CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_1_1);
    } else {
        curl_easy_setopt(e, CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_2TLS);
        /* wait for a connection still in its handshake: if it turns out to be
           HTTP/2, parallel requests share it instead of opening more */
        curl_easy_setopt(e, CURLOPT_PIPEWAIT, 1L);
    }
    if (t->timeout > 0) curl_easy_setopt(e, CURLOPT_TIMEOUT_MS, (long)(t->timeout * 1000));
    if (t->max_redirects > 0) {
        curl_easy_setopt(e, CURLOPT_FOLLOWLOCATION, 1L);
        curl_easy_setopt(e, CURLOPT_MAXREDIRS, (long)t->max_redirects);
    }

    if (c->ca_file) curl_easy_setopt(e, CURLOPT_CAINFO, c->ca_file); /* replaces the system store */
    else curl_easy_setopt(e, CURLOPT_SSL_OPTIONS, (long)CURLSSLOPT_NATIVE_CA);
    if (c->pin) curl_easy_setopt(e, CURLOPT_PINNEDPUBLICKEY, c->pin);

    if (!strcmp(t->method, "HEAD")) {
        curl_easy_setopt(e, CURLOPT_NOBODY, 1L);
    } else if (strcmp(t->method, "GET") || t->has_body) {
        curl_easy_setopt(e, CURLOPT_CUSTOMREQUEST, t->method);
    }
    if (t->has_body || !strcmp(t->method, "POST")) {
        curl_easy_setopt(e, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)t->body_length);
        curl_easy_setopt(e, CURLOPT_POSTFIELDS, t->body ? t->body : "");
    }
    curl_easy_setopt(e, CURLOPT_HTTPHEADER, t->request_headers);
}

/* Completes a transfer: on_complete runs exactly once, then it is freed. */
static void finish(gab_client *c, transfer *t, gab_error error, const char *message) {
    if (error == GAB_OK) deliver_response(t);
    gab_metrics m;
    memset(&m, 0, sizeof m);
    if (t->easy) {
        long connects = 0, redirects = 0;
        curl_off_t sent = 0;
        m.name_lookup = seconds(t->easy, CURLINFO_NAMELOOKUP_TIME_T);
        m.connect = seconds(t->easy, CURLINFO_CONNECT_TIME_T);
        m.tls_handshake = seconds(t->easy, CURLINFO_APPCONNECT_TIME_T);
        m.first_byte = seconds(t->easy, CURLINFO_STARTTRANSFER_TIME_T);
        m.total = seconds(t->easy, CURLINFO_TOTAL_TIME_T);
        curl_easy_getinfo(t->easy, CURLINFO_SIZE_UPLOAD_T, &sent);
        curl_easy_getinfo(t->easy, CURLINFO_REDIRECT_COUNT, &redirects);
        curl_easy_getinfo(t->easy, CURLINFO_NUM_CONNECTS, &connects);
        m.bytes_sent = (uint64_t)sent;
        m.redirects = (uint32_t)redirects;
        m.reused_connection = error == GAB_OK && connects == 0;
        curl_multi_remove_handle(c->multi, t->easy);
    }
    m.bytes_received = t->bytes_received;

    pthread_mutex_lock(&c->lock);
    remove_id(c->live, &c->live_count, t->id);
    pthread_mutex_unlock(&c->lock);

    for (transfer **p = &c->running; *p; p = &(*p)->next) {
        if (*p == t) {
            *p = t->next;
            break;
        }
    }
    if (t->callbacks.on_complete) t->callbacks.on_complete(t->callbacks.context, error, message ? message : "", &m);
    transfer_free(t);
}

static transfer *find_running(gab_client *c, gab_task id) {
    for (transfer *t = c->running; t; t = t->next)
        if (t->id == id) return t;
    return NULL;
}

/* ---- network thread --------------------------------------------------------- */

static void client_free(gab_client *c) {
    curl_multi_cleanup(c->multi);
    pthread_mutex_destroy(&c->lock);
    free(c->live);
    free(c->cancels);
    free(c->user_agent);
    free(c->ca_file);
    free(c->pin);
    free(c);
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
        pthread_mutex_unlock(&c->lock);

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
            if (curl_multi_add_handle(c->multi, t->easy) != CURLM_OK)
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

        int still_running = 0;
        curl_multi_perform(c->multi, &still_running);
        CURLMsg *msg;
        int left;
        while ((msg = curl_multi_info_read(c->multi, &left))) {
            if (msg->msg != CURLMSG_DONE) continue;
            transfer *t = NULL;
            curl_easy_getinfo(msg->easy_handle, CURLINFO_PRIVATE, (char **)&t);
            CURLcode result = msg->data.result;
            finish(c, t, map_error(result), result == CURLE_OK ? "" : (t->error[0] ? t->error : curl_easy_strerror(result)));
        }
        curl_multi_poll(c->multi, NULL, 0, 1000, NULL);
    }

    pthread_mutex_lock(&c->lock);
    bool detach = c->detach_on_exit;
    pthread_mutex_unlock(&c->lock);
    if (detach) client_free(c);
    return NULL;
}

/* ---- public API --------------------------------------------------------------- */

gab_client *gab_client_create(const gab_config *config) {
    pthread_once(&global_once, global_init);
    gab_config cfg = config ? *config : gab_config_default();
    gab_client *c = calloc(1, sizeof *c);
    c->multi = curl_multi_init();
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
    c->http_version = cfg.http_version == GAB_HTTP_1_1 ? GAB_HTTP_1_1 : GAB_HTTP_AUTOMATIC;
    curl_multi_setopt(c->multi, CURLMOPT_MAX_HOST_CONNECTIONS,
                      (long)(cfg.max_connections_per_host ? cfg.max_connections_per_host : 6));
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
    pthread_mutex_unlock(&c->lock);
    if (own_thread) { /* called from a callback: the thread cleans up after itself */
        pthread_detach(c->thread);
        return;
    }
    curl_multi_wakeup(c->multi);
    pthread_join(c->thread, NULL);
    client_free(c);
}

gab_task gab_client_start(gab_client *c, const gab_request *request, const gab_callbacks *callbacks) {
    if (!c || !request || !callbacks || !valid_url(request->url)) return 0;

    transfer *t = calloc(1, sizeof *t);
    t->method = strdup(request->method && *request->method ? request->method : "GET");
    t->url = strdup(request->url);
    t->timeout = request->timeout;
    t->max_redirects = request->max_redirects;
    t->callbacks = *callbacks;
    if (request->body) {
        t->has_body = true;
        t->body_length = request->body_length;
        t->body = malloc(request->body_length ? request->body_length : 1);
        memcpy(t->body, request->body, request->body_length);
    }
    bool has_content_type = false;
    for (size_t i = 0; i < request->header_count; i++) {
        const gab_header *h = &request->headers[i];
        if (!h->name || !h->value) continue;
        if (!strcasecmp(h->name, "Content-Type")) has_content_type = true;
        size_t n = strlen(h->name) + strlen(h->value) + 3;
        char *line = malloc(n);
        snprintf(line, n, "%s: %s", h->name, h->value);
        t->request_headers = curl_slist_append(t->request_headers, line);
        free(line);
    }
    /* curl would otherwise label every body application/x-www-form-urlencoded */
    if ((t->has_body || !strcmp(t->method, "POST")) && !has_content_type)
        t->request_headers = curl_slist_append(t->request_headers, "Content-Type:");

    pthread_mutex_lock(&c->lock);
    if (c->stopping) {
        pthread_mutex_unlock(&c->lock);
        transfer_free(t);
        return 0;
    }
    t->id = ++c->next_id;
    t->next = c->queued;
    c->queued = t;
    push_id(&c->live, &c->live_count, &c->live_cap, t->id);
    gab_task id = t->id;
    pthread_mutex_unlock(&c->lock);
    curl_multi_wakeup(c->multi);
    return id;
}

bool gab_client_cancel(gab_client *c, gab_task task) {
    if (!c || !task) return false;
    pthread_mutex_lock(&c->lock);
    bool live = false;
    for (size_t i = 0; i < c->live_count; i++) {
        if (c->live[i] == task) {
            live = true;
            break;
        }
    }
    if (live) push_id(&c->cancels, &c->cancel_count, &c->cancel_cap, task);
    pthread_mutex_unlock(&c->lock);
    if (live) curl_multi_wakeup(c->multi);
    return live;
}
