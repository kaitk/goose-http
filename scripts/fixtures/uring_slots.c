/* A native io_uring ring keeps a connection's sends by its slot, the low 32
   bits of its tag: a high fd number doesn't grow the table, a send left
   from a closed connection touches nothing of the next one in its slot, and
   a direct connection's close waits for its shutdown in flight. Built with
   shim/ring_epoll.c, shim/net.c, shim/mail.c, and shim/shared.c, and
   liburing. */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <unistd.h>

#include "../../shim/uring.c"

#define TAG(gen, slot) ((uint64_t)(gen) << 32 | (uint64_t)(slot))

static int64_t drain(int fd, unsigned char *out, size_t cap) {
    static unsigned char buf[1 << 16];
    int64_t got = 0;
    ssize_t r;
    while ((r = recv(fd, buf, sizeof buf, MSG_DONTWAIT)) > 0) {
        if (out && (size_t)got + (size_t)r <= cap) memcpy(out + got, buf, (size_t)r);
        got += r;
    }
    assert(r < 0 && errno == EAGAIN);
    return got;
}

/* Waits for tag's send, and returns its result. Others' completions are
   counted in *stale. */
static int32_t sent(int64_t h, uint64_t tag, int *stale) {
    for (int tries = 0; tries < 100; tries++) {
        ur_completion c[4];
        int32_t n = ur_wait(h, (ur_completions){c, 4}, 50, 0);
        for (int32_t i = 0; i < n; i++) {
            assert(c[i].send);
            if (c[i].tag == tag) return c[i].res;
            ++*stale;
        }
    }
    assert(!"no completion");
    return 0;
}

static void high_fd(void) {
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    int64_t h = ur_create(8, 8, 4096, UR_REQUIRE);
    assert(h > 0 && !UR_EMULATED(h));
    assert(dup2(sv[0], 60000) == 60000);
    int stale = 0;
    assert(ur_send(h, 60000, TAG(1, 3), (ur_bytes){(uint8_t *)"abc", 3}) == 0);
    assert(sent(h, TAG(1, 3), &stale) == 3 && stale == 0);
    assert(drain(sv[1], NULL, 0) == 3);
    assert(((struct ur *)(intptr_t)h)->nfds <= 1024);
    ur_destroy(h);
    close(60000);
    close(sv[0]);
    close(sv[1]);
}

static void reused_slot(void) {
    static uint8_t big[1 << 20];
    int x[2], y[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, x) == 0);
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, y) == 0);
    int64_t h = ur_create(8, 8, 4096, UR_REQUIRE);
    assert(h > 0 && !UR_EMULATED(h));

    /* x's peer doesn't read: part of the send stays in flight. */
    assert(ur_send(h, x[0], TAG(1, 0), (ur_bytes){big, sizeof big}) == 0);
    ur_completion c[4];
    assert(ur_wait(h, (ur_completions){c, 4}, 50, 0) == 0);
    ur_close(h, x[0], TAG(1, 0), 0);

    /* The next connection in slot 0, whose peer doesn't read yet either: a
       send in flight, and one behind it, when x's ends. */
    assert(ur_send(h, y[0], TAG(2, 0), (ur_bytes){big, sizeof big}) == 0);
    assert(ur_send(h, y[0], TAG(2, 0), (ur_bytes){(uint8_t *)"world", 5}) == 0);
    close(x[1]);
    int stale = 0;
    while (!stale) {
        int32_t n = ur_wait(h, (ur_completions){c, 4}, 50, 0);
        for (int32_t i = 0; i < n; i++) {
            assert(c[i].tag == TAG(1, 0) && c[i].send);
            stale++;
        }
    }
    /* y's bytes, each once and in order, and both its completions, after
       one of 0 bytes for each part of the first before its last. */
    static unsigned char got[(1 << 20) + 16];
    int64_t n = 0;
    int done = 0, parts = 0;
    for (int tries = 0; tries < 200 && done < 2; tries++) {
        int32_t k = ur_wait(h, (ur_completions){c, 4}, 10, 0);
        for (int32_t i = 0; i < k; i++) {
            assert(c[i].tag == TAG(2, 0) && c[i].send);
            if (c[i].more) {
                assert(c[i].res == 0 && !done);
                parts++;
                continue;
            }
            assert(c[i].res == (done ? 5 : (int32_t)sizeof big));
            done++;
        }
        n += drain(y[1], got + n, sizeof got - (size_t)n);
    }
    n += drain(y[1], got + n, sizeof got - (size_t)n);
    assert(done == 2 && parts > 0 && n == (int64_t)sizeof big + 5 && memcmp(got + sizeof big, "world", 5) == 0);
    assert(ur_wait(h, (ur_completions){c, 4}, 50, 0) == 0);
    ur_destroy(h);
    close(y[0]);
    close(y[1]);
}

/* Returns 0, or 1 when there are no direct descriptors here. */
static int direct_shutdown(void) {
    int64_t h = ur_create(64, 8, 4096, UR_REQUIRE | UR_DIRECT);
    if (h < 0) return 1;
    struct ur *u = (struct ur *)(intptr_t)h;
    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    socklen_t al = sizeof a;
    assert(lfd >= 0 && bind(lfd, (struct sockaddr *)&a, sizeof a) == 0 && listen(lfd, 8) == 0);
    assert(getsockname(lfd, (struct sockaddr *)&a, &al) == 0);
    ur_accept(h, lfd, 77);
    int cfd = socket(AF_INET, SOCK_STREAM, 0);
    assert(cfd >= 0 && connect(cfd, (struct sockaddr *)&a, sizeof a) == 0);
    int32_t fd = -1;
    for (int tries = 0; tries < 100 && fd < 0; tries++) {
        ur_completion c[4];
        int32_t n = ur_wait(h, (ur_completions){c, 4}, 50, 0);
        for (int32_t i = 0; i < n; i++) {
            assert(c[i].tag == 77 && c[i].res >= 0);
            fd = c[i].res;
        }
    }
    assert(UR_FD_DIRECT(fd));
    struct ur_ring *r = ur_ring_of(u, fd);
    struct ur_peer *p = &r->peers[UR_FD_SLOT(fd)];
    uint32_t open = r->open;

    assert(ur_direct_shutdown(fd, SHUT_WR) == 0 && p->shut == 1);
    ur_close(h, fd, TAG(1, 5), 0);
    assert(p->closing == 1 && r->open == open);
    ur_completion c[4];
    for (int tries = 0; tries < 100 && p->shut; tries++) assert(ur_wait(h, (ur_completions){c, 4}, 50, 0) == 0);
    assert(p->shut == 0 && p->closing == 0 && r->open == open - 1);
    unsigned char b;
    assert(recv(cfd, &b, 1, 0) == 0);

    ur_cancel(h, 77);
    for (int tries = 0; tries < 20; tries++) ur_wait(h, (ur_completions){c, 4}, 10, 0);
    ur_destroy(h);
    close(cfd);
    close(lfd);
    return 0;
}

int main(void) {
    alarm(60);
    int32_t e = ur_probe();
    if (e < 0) {
        printf("skipped: no io_uring here (%s)\n", strerror(-e));
        return 0;
    }
    struct rlimit l;
    assert(getrlimit(RLIMIT_NOFILE, &l) == 0);
    if (l.rlim_max != RLIM_INFINITY && l.rlim_max <= 60000) {
        printf("skipped: RLIMIT_NOFILE's hard limit is %lu\n", (unsigned long)l.rlim_max);
        return 0;
    }
    l.rlim_cur = 65536;
    assert(setrlimit(RLIMIT_NOFILE, &l) == 0);
    high_fd();
    reused_slot();
    int nodirect = direct_shutdown();
    printf("uring keeps sends by connection slot%s\n", nodirect ? " (no direct descriptors here)" : "");
}
