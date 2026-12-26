/* shim/uring.c's own io_uring calls, on a native ring: setup
   falls back where the kernel refuses IORING_SETUP_NO_SQARRAY, as before
   Linux 6.6, more requests than the submission queue holds and short submits
   lose none, a wait ends at its timeout, and a failed setup, like a ring
   destroyed, leaves no descriptor and no mapping. Built with
   shim/ring_epoll.c, shim/net.c, shim/mail.c, and shim/shared.c. */
#define _GNU_SOURCE
#include <assert.h>
#include <dirent.h>
#include <errno.h>
#include <linux/io_uring.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

static int refuse_no_sqarray, setups, setup_flags;
static unsigned max_submit = ~0u;
static int fail_register = -1;      /* the operation to fail */
static int fail_mmap;               /* the mapping to fail, counted from 1 */
static int maps;                    /* mapped and not yet unmapped */

static long test_syscall(long n, uintptr_t a, uintptr_t b, uintptr_t c, uintptr_t d, uintptr_t e, uintptr_t f) {
    if (n == __NR_io_uring_setup) {
        struct io_uring_params *p = (struct io_uring_params *)b;
        setups++;
        if (refuse_no_sqarray && p->flags & (1u << 16)) {
            errno = EINVAL;
            return -1;
        }
        setup_flags = (int)p->flags;
    }
    if (n == __NR_io_uring_register && (int)b == fail_register) {
        errno = ENOMEM;
        return -1;
    }
    if (n == __NR_io_uring_enter && b > max_submit) b = max_submit;
    return syscall(n, a, b, c, d, e, f);
}
static void *test_mmap(void *at, size_t len, int prot, int flags, int fd, off_t off) {
    if (fail_mmap > 0 && --fail_mmap == 0) {
        errno = ENOMEM;
        return MAP_FAILED;
    }
    void *m = mmap(at, len, prot, flags, fd, off);
    maps += m != MAP_FAILED;
    return m;
}
static int test_munmap(void *at, size_t len) {
    int r = munmap(at, len);
    maps -= r == 0;
    return r;
}
#define ARGS(n, a, b, c, d, e, f, ...) \
    test_syscall(n, (uintptr_t)(a), (uintptr_t)(b), (uintptr_t)(c), (uintptr_t)(d), (uintptr_t)(e), (uintptr_t)(f))
#define syscall(...) ARGS(__VA_ARGS__, 0, 0, 0, 0, 0)
#define mmap test_mmap
#define munmap test_munmap
#include "../../shim/uring.c"
#undef syscall
#undef mmap
#undef munmap

#define SENDS 40
#define ROUNDS 5

static int64_t ring(int32_t flags) {
    int64_t h = ur_create(8, 8, 4096, UR_REQUIRE | flags);
    assert(h > 0 && !UR_EMULATED(h));
    return h;
}

/* SENDS sends of 4 bytes, each from its own slot, through a queue of 8, ROUNDS
   times over, so its indices wrap: each completes once, and every byte
   arrives in the order queued. */
static void sends(int64_t h) {
    int sv[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
    for (uint32_t round = 0; round < ROUNDS; round++) {
        for (uint32_t i = 0; i < SENDS; i++)
            assert(ur_send(h, sv[0], (uint64_t)round << 32 | i, (ur_bytes){(uint8_t *)&i, sizeof i}) == 0);
        int seen[SENDS] = {0};
        for (int left = SENDS, tries = 0; left > 0; tries++) {
            assert(tries < 1000);
            ur_completion c[4];
            int32_t n = ur_wait(h, (ur_completions){c, 4}, 100000, 0);
            assert(n >= 0);
            for (int32_t k = 0; k < n; k++, left--) {
                assert(c[k].send && c[k].res == 4 && c[k].tag >> 32 == round);
                assert(seen[(uint32_t)c[k].tag]++ == 0);
            }
        }
        uint32_t got[SENDS];
        assert(recv(sv[1], got, sizeof got, MSG_DONTWAIT) == sizeof got);
        for (uint32_t i = 0; i < SENDS; i++) assert(got[i] == i);
    }

    /* The provided buffers, more times over than there are. */
    ur_recv(h, sv[0], 7);
    for (int i = 0; i < 30; i++) {
        char b = (char)i, out;
        assert(write(sv[1], &b, 1) == 1);
        ur_completion c;
        assert(ur_wait(h, (ur_completions){&c, 1}, 1000000, 0) == 1);
        assert(c.tag == 7 && c.res == 1 && c.buf >= 0 && c.more);
        ur_take(h, c.buf, 0, (ur_bytes){(uint8_t *)&out, 1});
        assert(out == b);
        ur_give(h, c.buf);
    }
    ur_close(h, sv[0], 7, 1);
    ur_completion last;
    assert(ur_wait(h, (ur_completions){&last, 1}, 1000000, 0) == 1);
    assert(last.tag == 7 && last.res == -ECANCELED && !last.more);
    close(sv[1]);
}

static int64_t now_us(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000000 + t.tv_nsec / 1000;
}

static void timeouts(int64_t h) {
    ur_completion c[4];
    int64_t t = now_us();
    assert(ur_wait(h, (ur_completions){c, 4}, 0, 0) == 0);
    assert(ur_wait(h, (ur_completions){c, 4}, 30000, 0) == 0);
    assert(ur_wait(h, (ur_completions){c, 4}, 30000, 10000) == 0);
    t = now_us() - t;
    assert(t >= 60000 && t < 5000000);
}

static int descriptors(void) {
    int n = 0;
    DIR *d = opendir("/proc/self/fd");
    assert(d);
    while (readdir(d)) n++;
    closedir(d);
    return n;
}

static void churn(void) {
    int fds = descriptors();
    for (int i = 0; i < 300; i++) ur_destroy(ring(i & 1 ? UR_DIRECT : 0));
    assert(descriptors() == fds && maps == 0);
}

/* Setup failing at each mapping and registration: the queues, the SQEs, the
   buffer ring, the file table, and the buffer ring's registration. */
static void failures(void) {
    int fds = descriptors();
    for (int k = 1; k <= 3; k++) {
        fail_mmap = k;
        assert(ur_create(8, 8, 4096, UR_REQUIRE) == -ENOMEM && fail_mmap == 0);
        assert(descriptors() == fds && maps == 0);
    }
    fail_register = IORING_REGISTER_FILES2;
    assert(ur_create(8, 8, 4096, UR_REQUIRE | UR_DIRECT) == -ENOMEM);
    fail_register = IORING_REGISTER_PBUF_RING;
    assert(ur_create(8, 8, 4096, UR_REQUIRE) == -ENOMEM);
    fail_register = -1;
    assert(descriptors() == fds && maps == 0);
}

int main(void) {
    int32_t e = ur_probe();
    if (e < 0) {
        printf("skipped: no io_uring here (%s)\n", strerror(-e));
        return 0;
    }
    for (refuse_no_sqarray = 0; refuse_no_sqarray < 2; refuse_no_sqarray++) {
        setups = 0;
        int64_t h = ring(0);
        if (refuse_no_sqarray) assert(setups == 2 && !(setup_flags & IORING_SETUP_NO_SQARRAY));
        sends(h);
        max_submit = 3;
        sends(h);
        max_submit = ~0u;
        timeouts(h);
        ur_destroy(h);
    }
    refuse_no_sqarray = 0;
    failures();
    churn();
    puts("uring setup, submits, waits, and teardown hold without liburing");
}
