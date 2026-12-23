/* net_conn_peer across threads: four threads accept on one listener, each
   compares a connection's kept peer with getpeername's and closes it with
   net_close, while four dial from 127.0.0.2 and 127.0.0.3 in turn and reset,
   so descriptors pass from one thread to another as fast as the kernel
   reuses them. A kept peer that outlives its close, or is cleared too late,
   shows as a mismatch: with net_close's clearing moved after close(2), 500
   connections caught it in 20 runs of 20, and 200 in 19 (2026-12-23). Built
   with shim/mail.c and shim/shared.c.

     peer_race [CONNECTIONS]   (default 5000, under a second) */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <assert.h>
#include <pthread.h>
#include <stdio.h>

#include "../../shim/net.c"

static int lfd, lport, rounds = 5000;
static atomic_int bad, served;

static void *worker(void *u) {
    (void)u;
    for (;;) {
        int fd = accept(lfd, NULL, NULL);
        if (fd < 0) return NULL;
        uint8_t kept[16], asked[16];
        int32_t p1 = net_conn_peer(fd, (net_bytes){ kept, 16 });
        int32_t p2 = net_peer(fd, (net_bytes){ asked, 16 });
        /* A client that reset first leaves getpeername nothing to say. */
        if (p2 >= 0 && (p1 != p2 || memcmp(kept, asked, 16) != 0) && atomic_fetch_add(&bad, 1) < 5)
            fprintf(stderr, "peer_race: fd %d: kept .%d port %d, getpeername .%d port %d\n", fd, kept[15], p1,
                    asked[15], p2);
        net_close(fd);
        atomic_fetch_add(&served, 1);
    }
}

static void *dialer(void *u) {
    long id = (long)u;
    for (int i = 0; i < rounds / 4; i++) {
        int s = socket(AF_INET, SOCK_STREAM, 0);
        struct sockaddr_in a = { .sin_family = AF_INET };
        inet_pton(AF_INET, (i + id) % 2 ? "127.0.0.2" : "127.0.0.3", &a.sin_addr);
        assert(bind(s, (struct sockaddr *)&a, sizeof a) == 0);
        a.sin_port = htons((uint16_t)lport);
        inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
        if (connect(s, (struct sockaddr *)&a, sizeof a) == 0) {
            /* A reset, so no port waits in TIME_WAIT. */
            struct linger lg = { 1, 0 };
            setsockopt(s, SOL_SOCKET, SO_LINGER, &lg, sizeof lg);
        }
        close(s);
    }
    return NULL;
}

int main(int argc, char **argv) {
    if (argc > 1) rounds = atoi(argv[1]);
    lfd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = { .sin_family = AF_INET };
    inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
    assert(bind(lfd, (struct sockaddr *)&a, sizeof a) == 0 && listen(lfd, 1024) == 0);
    socklen_t len = sizeof a;
    assert(getsockname(lfd, (struct sockaddr *)&a, &len) == 0);
    lport = ntohs(a.sin_port);
    pthread_t t;
    for (long i = 0; i < 4; i++) assert(pthread_create(&t, NULL, worker, NULL) == 0);
    pthread_t d[4];
    for (long i = 0; i < 4; i++) assert(pthread_create(&d[i], NULL, dialer, (void *)i) == 0);
    for (int i = 0; i < 4; i++) pthread_join(d[i], NULL);
    usleep(200000);
    printf("peer_race: %d connections, %d wrong\n", atomic_load(&served), atomic_load(&bad));
    return atomic_load(&bad) ? 1 : 0;
}
