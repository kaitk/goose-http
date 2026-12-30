/* Gives socket fd, key_updates.goose's client's or its server's, small buffers
   of a fixed size, so that what the server has for the client waits in the
   server. 0, or -1 when it fails. Linux and macOS. */
#include <stdint.h>
#include <sys/socket.h>

int32_t test_small_buffers(int32_t fd) {
    int size = 32768;
    return setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, sizeof size) < 0 ||
           setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof size) < 0 ? -1 : 0;
}
