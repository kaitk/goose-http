#include <stdint.h>
#include <string.h>

#pragma pack(push, 1)
typedef struct { uint8_t *data; int64_t len; } bytes;
#pragma pack(pop)

static int mode;
static int64_t now, calls;

void deadline_scenario(int32_t m) { mode = m; now = 1000; calls = 0; }
int64_t deadline_attempts(void) { return calls; }
int64_t net_clock_ms(void) { return now; }
int64_t net_send(int32_t fd, bytes data) {
    (void)fd; (void)data;
    now += 10;
    calls++;
    return mode == 1 && calls < 3 ? -4 : 1;
}
int64_t net_recv(int32_t fd, bytes data) {
    (void)fd; (void)data;
    now += 10;
    return ++calls < 3 ? -4 : 1;
}
int32_t net_poll(int32_t fd, uint32_t events, int32_t ms) {
    (void)fd; (void)events; (void)ms;
    return 4;
}
int32_t net_resolve(bytes host, bytes out, int32_t ms) {
    (void)host; (void)ms;
    memset(out.data, 0, (size_t)out.len);
    return 2;
}
int32_t net_connect(bytes addr, int32_t port, int32_t flags) {
    (void)addr; (void)port; (void)flags;
    now += 10;
    calls++;
    return -111;
}
int32_t net_connected(int32_t fd) { (void)fd; return 0; }
int32_t net_close(int32_t fd) { (void)fd; return 0; }
