/* test_unbuffered: on Windows, takes the send buffer from server socket fd, so
   that a send completes only once the client's side has taken it. With one,
   Windows takes a send of any size at once, and nothing waits for a client that
   doesn't read. 0, or -1 when it fails. Does nothing elsewhere. */
#include <stdint.h>
#ifdef _WIN32
#include <winsock2.h>
int32_t test_unbuffered(int32_t fd) {
    int size = 0;
    return setsockopt((SOCKET)(intptr_t)fd, SOL_SOCKET, SO_SNDBUF, (const char *)&size, sizeof size) ? -1 : 0;
}
#else
int32_t test_unbuffered(int32_t fd) {
    (void)fd;
    return 0;
}
#endif
