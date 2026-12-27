/* Sockets opened before the loops that serve them (http::open_listeners), on
   Linux and macOS: those of which each worker has its own. net_prepare puts
   them here, and net_listen and net_udp_open take the one for their address
   and port in place of opening another. The listeners that workers share are
   counted in the tables that share them. shim/net.c and shim/kqueue.c, one of
   which is in a program, each include this once. */
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

struct prepared {
    struct prepared *next;
    struct sockaddr_storage addr;   /* zeroed past len */
    socklen_t len;
    int type;                       /* SOCK_STREAM or SOCK_DGRAM */
    int32_t fd;
};
static struct prepared *prepared_list;
static pthread_mutex_t prepared_lock = PTHREAD_MUTEX_INITIALIZER;

static int prepared_is(const struct prepared *p, int type, const struct sockaddr_storage *addr,
                       socklen_t len) {
    return p->type == type && p->len == len && memcmp(&p->addr, addr, len) == 0;
}

/* Keeps fd, which it then owns. Returns 0 when out of memory, with fd the
   caller's still. */
static int net_prepared_put(int type, const struct sockaddr_storage *addr, socklen_t len, int32_t fd) {
    struct prepared *p = calloc(1, sizeof *p);
    if (!p) return 0;
    p->addr = *addr;
    p->len = len;
    p->type = type;
    p->fd = fd;
    pthread_mutex_lock(&prepared_lock);
    p->next = prepared_list;
    prepared_list = p;
    pthread_mutex_unlock(&prepared_lock);
    return 1;
}

/* One of the sockets kept for addr, the caller's from then on, or -1. */
static int32_t net_prepared_take(int type, const struct sockaddr_storage *addr, socklen_t len) {
    int32_t fd = -1;
    pthread_mutex_lock(&prepared_lock);
    for (struct prepared **at = &prepared_list; *at; at = &(*at)->next) {
        struct prepared *p = *at;
        if (!prepared_is(p, type, addr, len)) continue;
        fd = p->fd;
        *at = p->next;
        free(p);
        break;
    }
    pthread_mutex_unlock(&prepared_lock);
    return fd;
}

/* Closes the sockets kept for addr, or every one for a NULL addr. */
static void net_prepared_close(int type, const struct sockaddr_storage *addr, socklen_t len) {
    pthread_mutex_lock(&prepared_lock);
    struct prepared **at = &prepared_list;
    while (*at) {
        struct prepared *p = *at;
        if (addr && !prepared_is(p, type, addr, len)) {
            at = &p->next;
            continue;
        }
        close(p->fd);
        *at = p->next;
        free(p);
    }
    pthread_mutex_unlock(&prepared_lock);
}
