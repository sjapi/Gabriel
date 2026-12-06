# The C API

Use Gabriel from C, or from any language that can call C.

The Swift API is a thin layer over a C library, `CGabriel`. Its whole API is
one header, `gabriel.h`, with every function prefixed `gab_`.

A client owns one network thread that drives all transfers through libcurl's
multi interface. Requests start and cancel from any thread; callbacks run on
the network thread in this order for each request:

```text
on_response (at most once)  ->  on_data (zero or more)  ->  on_complete (exactly once)
```

```c
#include "gabriel.h"

static void on_data(void *ctx, const void *data, size_t length) { fwrite(data, 1, length, stdout); }

static void on_complete(void *ctx, gab_error error, const char *message, const gab_metrics *m) {
    fprintf(stderr, "%s in %.0f ms\n", gab_error_name(error), m->total * 1000);
}

gab_client *client = gab_client_create(NULL);
gab_request request = gab_request_make("GET", "https://example.com");
gab_callbacks callbacks = {.on_data = on_data, .on_complete = on_complete};
gab_task task = gab_client_start(client, &request, &callbacks);
/* ... */
gab_client_destroy(client);   /* cancels what is still running */
```

Request data is copied when a request starts, so it may live on the stack.
TLS certificates are verified against the system trust store unless
`gab_config.ca_file` names a PEM bundle; `pinned_public_key` adds pinning.
HTTPS uses HTTP/2 when the server offers it; set `gab_config.http_version` to
`GAB_HTTP_1_1` to always use HTTP/1.1, or to `GAB_HTTP_3` to try HTTP/3 (QUIC)
first with HTTP/2 as the fallback.

WebSockets are transfers on the same thread. `gab_ws_open` takes a request
and `gab_ws_callbacks`; `gab_ws_send` queues a message from any thread, and
`gab_ws_close` starts the close handshake:

```text
on_open (at most once)  ->  on_message (zero or more)  ->  on_close (exactly once)
```

The C reference is generated from the comments in `gabriel.h`:

- ``CGabriel``
