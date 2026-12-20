/* The emulated ring's pass of a burst (RP(send_pass)): one that finds
   nothing queued goes out inside the call, what the socket doesn't take
   follows in order, a refused one completes with its error, and one behind
   queued sends waits its turn. Built with shim/net.c, shim/mail.c, and
   shim/shared.c. */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include "../../shim/ring_epoll.c"

#define BIG (1 << 18)

static unsigned char got[BIG];

/* Receives what's there, up to cap bytes, into got from at. */
static int64_t drain(int fd, int64_t at, int64_t cap) {
    int64_t n = 0;
    ssize_t r;
    while (n < cap && (r = recv(fd, got + at + n, (size_t)(cap - n), MSG_DONTWAIT)) > 0) n += r;
    return n;
}

/* Waits for one completion and returns it. */
static rp_completion one(int64_t h) {
    rp_completion c[4];
    int32_t n = urp_wait(h, (rp_completions){c, 4}, 1000000, 0);
    assert(n == 1 && c[0].send && c[0].buf == -1);
    return c[0];
}

static void none(int64_t h) {
    rp_completion c;
    assert(urp_wait(h, (rp_completions){&c, 1}, 0, 0) == 0);
}

int main(void) {
    alarm(60);
    static unsigned char data[BIG];
    for (int i = 0; i < BIG; i++) data[i] = (unsigned char)(i * 7 % 251);
    int sv[2], small = 4096;
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    assert(setsockopt(sv[0], SOL_SOCKET, SO_SNDBUF, &small, sizeof small) == 0);
    assert(fcntl(sv[0], F_SETFL, O_NONBLOCK) == 0);
    int64_t h = urp_create(8, 8, 4096, 0);
    assert(h > 0);
    struct rp *u = (struct rp *)(intptr_t)h;

    /* A queued send registers the socket, as a receive does in the loop. */
    assert(urp_send(h, sv[0], 1, (rp_bytes){data, 3}) == 0);
    rp_completion c = one(h);
    assert(c.tag == 1 && c.res == 3 && !c.more);
    assert(drain(sv[1], 0, BIG) == 3);

    /* All taken: 1, the bytes already there, and one completion of 0. */
    assert(urp_send_pass(h, sv[0], 2, (rp_bytes){data, 100}, 0) == 1);
    assert(drain(sv[1], 0, BIG) == 100 && memcmp(got, data, 100) == 0);
    c = one(h);
    assert(c.tag == 2 && c.res == 0 && !c.more);
    none(h);

    /* Partly taken: w at once, then the rest, len - w, in order. */
    assert(urp_send_pass(h, sv[0], 3, (rp_bytes){data, BIG}, 0) == 0);
    int64_t w = 0, n = drain(sv[1], 0, BIG);
    for (int end = 0; !end;) {
        rp_completion k[4];
        int32_t m = urp_wait(h, (rp_completions){k, 4}, 1000, 0);
        assert(m >= 0);
        for (int32_t i = 0; i < m; i++) {
            assert(!end && k[i].tag == 3 && k[i].send && k[i].buf == -1);
            if (!w) {
                /* The first has the bytes the call sent. */
                assert(k[i].more && k[i].res > 0 && k[i].res < BIG);
                w = k[i].res;
            } else if (k[i].more) {
                assert(k[i].res == 0);
            } else {
                assert(k[i].res == BIG - w);
                end = 1;
            }
        }
        n += drain(sv[1], n, BIG - n);
    }
    n += drain(sv[1], n, BIG - n);
    assert(n == BIG && memcmp(got, data, BIG) == 0);
    none(h);

    /* A socket filled behind the ring's back refuses with EAGAIN: the pass
       queues, and the socket waits for its writable edge, not another try. */
    while (send(sv[0], data, BIG, MSG_DONTWAIT) > 0) {}
    assert(urp_send_pass(h, sv[0], 4, (rp_bytes){data, 10}, 0) == 0);
    assert(!u->fds[sv[0]].writable && u->fds[sv[0]].sends);
    none(h);
    while (drain(sv[1], 0, BIG) > 0) {}
    c = one(h);
    assert(c.tag == 4 && c.res == 10 && !c.more);
    assert(drain(sv[1], 0, BIG) == 10 && memcmp(got, data, 10) == 0);

    /* Behind a queued send, a pass queues too, and nothing goes out
       before the next wait. */
    assert(urp_send(h, sv[0], 5, (rp_bytes){(unsigned char *)"xyz", 3}) == 0);
    assert(urp_send_pass(h, sv[0], 6, (rp_bytes){(unsigned char *)"123", 3}, 0) == 0);
    assert(drain(sv[1], 0, BIG) == 0);
    rp_completion k[4];
    assert(urp_wait(h, (rp_completions){k, 4}, 1000000, 0) == 2);
    assert(k[0].tag == 5 && k[0].res == 3 && !k[0].more);
    assert(k[1].tag == 6 && k[1].res == 3 && !k[1].more);
    assert(drain(sv[1], 0, BIG) == 6 && memcmp(got, "xyz123", 6) == 0);

    /* Refused by a closed peer: 0, and one completion with the error. */
    close(sv[1]);
    assert(urp_send_pass(h, sv[0], 7, (rp_bytes){data, 10}, 0) == 0);
    assert(!u->fds[sv[0]].sends);
    c = one(h);
    assert(c.tag == 7 && c.res == -EPIPE && !c.more);
    none(h);

    close(sv[0]);
    urp_destroy(h);
    puts("emulated ring's pass sends inline, in order, and queues behind sends");
}
