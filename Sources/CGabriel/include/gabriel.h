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
 * Do not call gab_client_destroy from inside a callback.
 *
 * TLS: by default certificates are verified against the operating system's
 * trust store (Apple SecTrust on iOS and macOS). Setting gab_config.ca_file
 * replaces the system store with that PEM bundle.
 */
#ifndef GABRIEL_H
#define GABRIEL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct gab_client gab_client;

/* Identifies a started request; 0 is never a valid task. */
typedef uint64_t gab_task;

typedef enum gab_error {
    GAB_OK = 0,
    GAB_ERR_INVALID_ARGUMENT = 1,
    GAB_ERR_CANCELLED = 2,
    GAB_ERR_TIMEOUT = 3,
    GAB_ERR_RESOLVE = 4,            /* host name could not be resolved */
    GAB_ERR_CONNECT = 5,            /* connection refused or unreachable */
    GAB_ERR_TLS = 6,                /* handshake, certificate or pin failure */
    GAB_ERR_TOO_MANY_REDIRECTS = 7,
    GAB_ERR_SEND = 8,
    GAB_ERR_RECEIVE = 9,
    GAB_ERR_PROTOCOL = 10,          /* malformed or unsupported response */
    GAB_ERR_INTERNAL = 11,
} gab_error;

typedef struct gab_header {
    const char *name;
    const char *value;
} gab_header;

/* ---- client ------------------------------------------------------------- */

typedef struct gab_config {
    const char *user_agent;          /* NULL: "Gabriel/<version>" */
    const char *ca_file;             /* PEM bundle replacing the system trust store, or NULL */
    const char *pinned_public_key;   /* "sha256//<base64>[;sha256//...]" or NULL */
    double connect_timeout;          /* seconds; 0: 15 */
    uint32_t max_connections_per_host; /* 0: 6 */
} gab_config;

gab_config gab_config_default(void);

/* NULL config uses the defaults. Strings in the config are copied. */
gab_client *gab_client_create(const gab_config *config);

/* Cancels unfinished requests (their on_complete runs with GAB_ERR_CANCELLED
 * before this returns), stops the network thread and frees the client. */
void gab_client_destroy(gab_client *client);

/* ---- requests ----------------------------------------------------------- */

typedef struct gab_request {
    const char *method;              /* "GET", "POST", ...; NULL: "GET" */
    const char *url;                 /* http:// or https:// */
    const gab_header *headers;
    size_t header_count;
    const void *body;                /* copied when the request starts */
    size_t body_length;
    double timeout;                  /* whole transfer, seconds; 0: no limit */
    uint32_t max_redirects;          /* 0: redirects are returned, not followed */
} gab_request;

/* GET, no body, 60 s timeout, up to 10 redirects. */
gab_request gab_request_make(const char *method, const char *url);

typedef struct gab_response {
    int status;                      /* final status after redirects */
    int http_version;                /* 10, 11, 20 or 30 */
    const char *url;                 /* effective URL after redirects */
    const gab_header *headers;        /* of the final response, in order received */
    size_t header_count;
} gab_response;

typedef struct gab_metrics {
    double name_lookup;              /* seconds since start, cumulative */
    double connect;
    double tls_handshake;
    double first_byte;
    double total;
    uint64_t bytes_sent;             /* request body bytes */
    uint64_t bytes_received;         /* response body bytes, after decoding */
    uint32_t redirects;
    bool reused_connection;
} gab_metrics;

typedef struct gab_callbacks {
    void *context;
    /* Final response head; pointers are valid only during the call. */
    void (*on_response)(void *context, const gab_response *response);
    /* A piece of the decoded body. */
    void (*on_data)(void *context, const void *data, size_t length);
    /* Always called exactly once, last. message is a readable detail or "". */
    void (*on_complete)(void *context, gab_error error, const char *message, const gab_metrics *metrics);
} gab_callbacks;

/* Starts a request. Returns 0 without calling any callback when the client,
 * request or URL is invalid. Request data is copied before returning. */
gab_task gab_client_start(gab_client *client, const gab_request *request, const gab_callbacks *callbacks);

/* Cancels a running request; its on_complete follows with GAB_ERR_CANCELLED.
 * Returns false when the task is unknown or already finished. */
bool gab_client_cancel(gab_client *client, gab_task task);

/* ---- misc --------------------------------------------------------------- */

const char *gab_error_name(gab_error error);

/* "Gabriel/0.1.0 libcurl/x.y.z OpenSSL/x.y.z ..." */
const char *gab_version(void);

#ifdef __cplusplus
}
#endif

#endif /* GABRIEL_H */
