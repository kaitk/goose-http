/* net_conn_peer keeps a connection's peer until net_close: a client that
   resets still has its address, where getpeername gives ENOTCONN; and once
   the descriptor is closed and the kernel gives its number to a connection
   from another address, a thread other than the one that kept the first
   finds the second's address and port; and the table's last descriptor and
   the first past it answer right. Built with shim/mail.c and shim/shared.c.
   It passes under ThreadSanitizer too (-fsanitize=thread), which
   test-drain.sh doesn't build. */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <sys/resource.h>

#include "../../shim/net.c"

struct ask {
    int32_t fd;
    uint8_t addr[16];
    int32_t port;
};

static void *ask(void *p) {
    struct ask *a = p;
    a->port = net_conn_peer(a->fd, (net_bytes){ a->addr, 16 });
    return NULL;
}

/* A thread of its own, as another worker. */
static struct ask ask_from_thread(int32_t fd) {
    struct ask a = { .fd = fd };
    pthread_t t;
    assert(pthread_create(&t, NULL, ask, &a) == 0);
    assert(pthread_join(t, NULL) == 0);
    return a;
}

static int dial(const char *from, int port, int *local_port) {
    int s = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = { .sin_family = AF_INET };
    inet_pton(AF_INET, from, &a.sin_addr);
    assert(bind(s, (struct sockaddr *)&a, sizeof a) == 0);
    a.sin_port = htons((uint16_t)port);
    inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
    assert(connect(s, (struct sockaddr *)&a, sizeof a) == 0);
    socklen_t len = sizeof a;
    assert(getsockname(s, (struct sockaddr *)&a, &len) == 0);
    *local_port = ntohs(a.sin_port);
    return s;
}

static void check(struct ask a, const char *from, int port) {
    uint8_t want[16] = { [10] = 0xff, [11] = 0xff };
    inet_pton(AF_INET, from, want + 12);
    if (a.port != port || memcmp(a.addr, want, 16) != 0) {
        fprintf(stderr, "peer_reuse: fd %d: port %d, not %d from %s\n", a.fd, a.port, port, from);
        exit(1);
    }
}

int main(void) {
    int l = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = { .sin_family = AF_INET };
    inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
    assert(bind(l, (struct sockaddr *)&a, sizeof a) == 0 && listen(l, 4) == 0);
    socklen_t len = sizeof a;
    assert(getsockname(l, (struct sockaddr *)&a, &len) == 0);
    int port = ntohs(a.sin_port);

    int p1, p2;
    int c1 = dial("127.0.0.2", port, &p1);
    int32_t fd = accept(l, NULL, NULL);
    check(ask_from_thread(fd), "127.0.0.2", p1);

    /* The client resets: getpeername can't say, the kept address can. */
    struct linger lg = { 1, 0 };
    assert(setsockopt(c1, SOL_SOCKET, SO_LINGER, &lg, sizeof lg) == 0);
    close(c1);
    usleep(100000);
    uint8_t buf[16];
    char byte;
    assert(recv(fd, &byte, 1, 0) < 0);
    assert(net_peer(fd, (net_bytes){ buf, 16 }) == -ENOTCONN);
    check(ask_from_thread(fd), "127.0.0.2", p1);

    /* The kernel gives the lowest free number to the next connection. */
    assert(net_close(fd) == 0);
    int c2 = dial("127.0.0.3", port, &p2);
    assert(accept(l, NULL, NULL) == fd);
    check(ask_from_thread(fd), "127.0.0.3", p2);
    check(ask_from_thread(fd), "127.0.0.3", p2);

    /* The last descriptor the table keeps, and the first past it, which
       asks each time, where the hard open-file limit reaches them: Linux's
       default fs.nr_open, 1048576, stops short of the second. */
    struct rlimit r;
    assert(getrlimit(RLIMIT_NOFILE, &r) == 0);
    int32_t edge = NET_PEER_BLOCK * NET_PEER_BLOCKS;
    for (int32_t e = edge - 1; e <= edge; e++) {
        if (r.rlim_max != RLIM_INFINITY && r.rlim_max <= (rlim_t)e) {
            printf("peer_reuse: descriptor %d skipped, past the hard open-file limit\n", e);
            continue;
        }
        r.rlim_cur = (rlim_t)e + 1;
        assert(setrlimit(RLIMIT_NOFILE, &r) == 0);
        assert(dup2(fd, e) == e);
        check(ask_from_thread(e), "127.0.0.3", p2);
        check(ask_from_thread(e), "127.0.0.3", p2);
        assert(net_close(e) == 0);
    }

    net_close(fd);
    close(c2);
    close(l);
    puts("peer_reuse: ok");
    return 0;
}
