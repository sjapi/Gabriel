#include "test_proxy.h"
#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <unistd.h>

#define MAX_PAIRS 64

typedef struct pair {
    struct ts_proxy *proxy;
    int fds[2];             /* client side, target side */
    atomic_bool silent;
    pthread_t thread;
} pair;

struct ts_proxy {
    int listen_fd;
    uint16_t port, target_port;
    pthread_t acceptor;
    atomic_bool stopping;
    atomic_uint accepted;
    pthread_mutex_t lock;
    pair *pairs[MAX_PAIRS];
    int pair_count;
};

static void *pair_main(void *arg) {
    pair *p = arg;
    char buf[65536];
    while (!atomic_load(&p->proxy->stopping)) {
        if (atomic_load(&p->silent)) { /* keep both sockets open, copy nothing */
            usleep(10000);
            continue;
        }
        struct pollfd fds[2] = {{.fd = p->fds[0], .events = POLLIN}, {.fd = p->fds[1], .events = POLLIN}};
        if (poll(fds, 2, 20) <= 0) continue;
        if (atomic_load(&p->silent)) continue;
        for (int i = 0; i < 2; i++) {
            if (!(fds[i].revents & (POLLIN | POLLHUP | POLLERR))) continue;
            ssize_t n = read(p->fds[i], buf, sizeof buf);
            if (n <= 0) { /* one end closed: close the other, as a real path would */
                shutdown(p->fds[1 - i], SHUT_RDWR);
                return NULL;
            }
            for (ssize_t off = 0; off < n;) {
                ssize_t w = write(p->fds[1 - i], buf + off, (size_t)(n - off));
                if (w <= 0) return NULL;
                off += w;
            }
        }
    }
    return NULL;
}

static void *accept_main(void *arg) {
    ts_proxy *x = arg;
    for (;;) {
        int fd = accept(x->listen_fd, NULL, NULL);
        if (fd < 0) return NULL;
        if (atomic_load(&x->stopping)) {
            close(fd);
            return NULL;
        }
        int out = socket(AF_INET, SOCK_STREAM, 0);
        struct sockaddr_in to = {.sin_family = AF_INET, .sin_port = htons(x->target_port),
                                 .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
        pthread_mutex_lock(&x->lock);
        if (connect(out, (struct sockaddr *)&to, sizeof to) != 0 || x->pair_count == MAX_PAIRS) {
            pthread_mutex_unlock(&x->lock);
            close(out);
            close(fd);
            continue;
        }
        pair *p = calloc(1, sizeof *p);
        p->proxy = x;
        p->fds[0] = fd;
        p->fds[1] = out;
        x->pairs[x->pair_count++] = p;
        atomic_fetch_add(&x->accepted, 1);
        pthread_create(&p->thread, NULL, pair_main, p);
        pthread_mutex_unlock(&x->lock);
    }
}

ts_proxy *ts_proxy_start(uint16_t target_port) {
    ts_proxy *x = calloc(1, sizeof *x);
    x->target_port = target_port;
    pthread_mutex_init(&x->lock, NULL);
    x->listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    int one = 1;
    setsockopt(x->listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t len = sizeof addr;
    if (bind(x->listen_fd, (struct sockaddr *)&addr, sizeof addr) != 0 || listen(x->listen_fd, 64) != 0 ||
        getsockname(x->listen_fd, (struct sockaddr *)&addr, &len) != 0) {
        close(x->listen_fd);
        free(x);
        return NULL;
    }
    x->port = ntohs(addr.sin_port);
    pthread_create(&x->acceptor, NULL, accept_main, x);
    return x;
}

uint16_t ts_proxy_port(const ts_proxy *x) { return x->port; }
uint32_t ts_proxy_connections(const ts_proxy *x) { return atomic_load(&x->accepted); }

void ts_proxy_go_silent(ts_proxy *x) {
    pthread_mutex_lock(&x->lock);
    for (int i = 0; i < x->pair_count; i++) atomic_store(&x->pairs[i]->silent, true);
    pthread_mutex_unlock(&x->lock);
}

void ts_proxy_stop(ts_proxy *x) {
    if (!x) return;
    atomic_store(&x->stopping, true);
    shutdown(x->listen_fd, SHUT_RDWR);
    close(x->listen_fd);
    pthread_join(x->acceptor, NULL);
    for (int i = 0; i < x->pair_count; i++) {
        pair *p = x->pairs[i];
        pthread_join(p->thread, NULL);
        close(p->fds[0]);
        close(p->fds[1]);
        free(p);
    }
    pthread_mutex_destroy(&x->lock);
    free(x);
}
