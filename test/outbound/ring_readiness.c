#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <fcntl.h>
#include <stdint.h>
#include <sys/socket.h>
#include <unistd.h>

#pragma pack(push, 1)
typedef struct { uint64_t tag; int32_t res, buf; uint8_t more, send; } completion;
typedef struct { completion *data; int64_t len; } completions;
#pragma pack(pop)

int64_t ur_create(int32_t, int32_t, int32_t, int32_t);
void ur_bind(int64_t, uint64_t);
int32_t ur_wait(int64_t, completions, int32_t, int32_t);
uint64_t ur_socket(int64_t, int32_t);
void ur_disarm(int64_t, uint64_t, uint64_t);
void ur_destroy(int64_t);
int32_t net_arm(int32_t, uint32_t, uint64_t);
void net_disarm(uint64_t);

#define TAG (UINT64_C(1) << 61)

static void pair(int f[2]) {
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, f) == 0);
    assert(fcntl(f[0], F_SETFL, O_NONBLOCK) == 0);
    assert(fcntl(f[1], F_SETFL, O_NONBLOCK) == 0);
}
static void put(int fd) { assert(write(fd, "x", 1) == 1); }
static void take(int fd) { char c; assert(read(fd, &c, 1) == 1 && c == 'x'); }
static int wait_for(int64_t h, completion *out, int64_t cap, int ms) {
    int n = ur_wait(h, (completions){ out, cap }, ms, 0);
    assert(n >= 0 && n <= cap);
    for (int i = 0; i < n; i++) {
        assert(out[i].tag == TAG && out[i].buf >= 0 && !out[i].send && !out[i].more);
    }
    return n;
}

int32_t readiness_regression(void) {
    for (int round = 0; round < 5; round++) {
        int64_t h = ur_create(32, 8, 1024, 1);
        assert(h > 0);
        ur_bind(h, TAG);
        int a[2], b[2]; pair(a); pair(b);
        completion out[8];

        /* Both sockets can report in one wait; readiness is one-shot. */
        assert(net_arm(a[0], 1, 0x100001) == 0);
        assert(net_arm(b[0], 1, 0x100002) == 0);
        put(a[1]); put(b[1]);
        int seen = 0;
        while (seen != 3) {
            int n = wait_for(h, out, 8, 1000);
            assert(n > 0);
            for (int i = 0; i < n; i++) {
                uint64_t k = ur_socket(h, out[i].buf);
                assert(k == 0x100001 || k == 0x100002);
                int bit = k == 0x100001 ? 1 : 2;
                assert(!(seen & bit)); seen |= bit;
            }
        }
        assert(wait_for(h, out, 8, 0) == 0);
        take(a[0]); take(b[0]);

        /* Mail/timeout cancels a wait before the peer sends anything. */
        assert(net_arm(a[0], 1, 0x200001) == 0);
        assert(wait_for(h, out, 8, 0) == 0);
        net_disarm(0x200001);
        put(a[1]);
        assert(wait_for(h, out, 8, 0) == 0);
        assert(net_arm(a[0], 1, 0x200002) == 0);
        assert(wait_for(h, out, 8, 1000) == 1);
        assert(ur_socket(h, out[0].buf) == 0x200002);
        take(a[0]);

        /* An exchange can stop waiting after several completions queued. */
        assert(net_arm(a[0], 1, 0x300001) == 0);
        assert(net_arm(b[0], 1, 0x300001) == 0);
        put(a[1]); put(b[1]);
        int n = wait_for(h, out, 1, 1000);
        assert(n == 1);
        net_disarm(0x300001);
        assert(ur_socket(h, out[0].buf) == 0);
        n = wait_for(h, out, 8, 0);
        for (int i = 0; i < n; i++) assert(ur_socket(h, out[i].buf) == 0);
        take(a[0]); take(b[0]);

        /* Reusing an fd cannot give an old completion the new wait's key. */
        assert(net_arm(a[0], 1, 0x400001) == 0);
        put(a[1]);
        assert(wait_for(h, out, 8, 1000) == 1);
        int old = out[0].buf, fd = a[0];
        close(a[0]); close(a[1]);
        pair(a);
        if (a[0] != fd) { assert(dup2(a[0], fd) == fd); close(a[0]); a[0] = fd; }
        assert(net_arm(a[0], 1, 0x400002) == 0);
        net_disarm(0x400001);
        assert(ur_socket(h, old) == 0);
        put(a[1]);
        assert(wait_for(h, out, 8, 1000) == 1);
        assert(ur_socket(h, out[0].buf) == 0x400002);
        take(a[0]);

        assert(net_arm(a[0], 1, 0x510001) == 0);
        assert(net_arm(b[0], 1, 0x510002) == 0);
        ur_disarm(h, 0x510000, UINT64_C(0xfffff000));
        put(a[1]); put(b[1]);
        assert(wait_for(h, out, 8, 0) == 0);
        take(a[0]); take(b[0]);

        for (int i = 0; i < 500; i++) {
            assert(net_arm(a[0], 4, 0x600001) == 0);
            assert(wait_for(h, out, 8, 1000) == 1);
            assert(ur_socket(h, out[0].buf) == 0x600001);
        }
        assert(net_arm(-1, 1, 7) < 0);
        assert(net_arm(a[0], 1, 0x700001) == 0);
        close(a[1]);
        assert(wait_for(h, out, 8, 1000) == 1);
        assert(ur_socket(h, out[0].buf) == 0x700001);
        assert(net_arm(b[0], 1, 0x700002) == 0);
        ur_destroy(h);
        assert(net_arm(b[0], 1, 0x700003) == -38);
        close(a[0]); close(b[0]); close(b[1]);
    }
    return 1;
}
