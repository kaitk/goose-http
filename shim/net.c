/* The kernel calls the server makes on Linux, for src/sys.goose. goose build
   compiles this beside the program (the root file's sidecar), so it sees none
   of the generated C: it spells out the layouts it shares with Goose, per
   spec C.2.

   Every function returns what its syscall returns on success and -errno on
   failure. None of them keeps a pointer into Goose memory after it returns. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <netinet/udp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <linux/sockios.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/inotify.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/sendfile.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/vfs.h>
#include <time.h>
#include <unistd.h>

#include "prepared.h"

/* src/sys.goose spells these out as numbers; this keeps them honest on any
   target the C compiles for. */
_Static_assert(EINTR == 4 && EAGAIN == 11 && EPIPE == 32 && ECONNABORTED == 103 &&
               ECONNRESET == 104 && EADDRINUSE == 98 && EMFILE == 24 && ENFILE == 23 &&
               EINVAL == 22 && ENOENT == 2 && EACCES == 13 && ENOTDIR == 20 && EISDIR == 21 &&
               ENAMETOOLONG == 36 && EAFNOSUPPORT == 97 && ENOTCONN == 107 && ETIMEDOUT == 110 &&
               ECONNREFUSED == 111 && EINPROGRESS == 115,
               "errno values differ from src/sys.goose");
_Static_assert(EPOLLIN == 0x001 && EPOLLOUT == 0x004 && EPOLLERR == 0x008 &&
               EPOLLHUP == 0x010 && EPOLLRDHUP == 0x2000 && EPOLLET == 1u << 31,
               "epoll event bits differ from src/sys.goose");
_Static_assert(EPOLL_CTL_ADD == 1 && EPOLL_CTL_DEL == 2 && EPOLL_CTL_MOD == 3,
               "epoll_ctl ops differ from src/sys.goose");
_Static_assert(SHUT_WR == 1, "shutdown's how differs from src/sys.goose");

/* The layouts shared with Goose, packed as Goose packs them (spec C.2): a
   u8[:] and an i64[:], passed by value, sys::PollEvent, and a slice of it. */
#pragma pack(push, 1)
typedef struct { uint8_t *data; int64_t len; } net_bytes;
typedef struct { int64_t *data; int64_t len; } net_i64s;
typedef struct { uint32_t events; uint64_t tag; } net_event;
typedef struct { net_event *data; int64_t len; } net_events;
#pragma pack(pop)
_Static_assert(sizeof(net_bytes) == sizeof(void *) + 8 && sizeof(net_i64s) == sizeof(void *) + 8 &&
               sizeof(net_event) == 12 && sizeof(net_events) == sizeof(void *) + 8,
               "not packed as Goose packs them");

/* Flags of net_listen, net_accept, and net_prepare; sys::NONBLOCK, REUSEPORT,
   UNIX, V6ONLY, SMALL_BUFFERS, and UDP. */
#define NET_NONBLOCK 1
#define NET_REUSEPORT 2
#define NET_UNIX 4
#define NET_V6ONLY 8
#define NET_SMALL_BUFFERS 16
#define NET_UDP 32

/* epoll_wait converts this many kernel events per call at most. */
#define NET_MAX_EVENTS 1024

/* The socket address net_listen's addr, port, and flags name, into ss: a
   Unix socket's path, an IPv4-mapped address as IPv4, another 16 bytes as
   IPv6, or none as every IPv4 address. Returns 0, or an errno value. */
static int net_sockaddr(net_bytes addr, int32_t port, int32_t flags, struct sockaddr_storage *ss,
                        socklen_t *len) {
    static const uint8_t mapped[12] = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    memset(ss, 0, sizeof *ss);
    if (flags & NET_UNIX) {
        struct sockaddr_un *u = (struct sockaddr_un *)ss;
        if (addr.len == 0 || memchr(addr.data, 0, (size_t)addr.len)) return EINVAL;
        if (addr.len >= (int64_t)sizeof u->sun_path) return ENAMETOOLONG;
        u->sun_family = AF_UNIX;
        memcpy(u->sun_path, addr.data, (size_t)addr.len);
        *len = sizeof *u;
        return 0;
    }
    if (addr.len == 0 || (addr.len == 16 && memcmp(addr.data, mapped, 12) == 0)) {
        struct sockaddr_in *a = (struct sockaddr_in *)ss;
        a->sin_family = AF_INET;
        a->sin_port = htons((uint16_t)port);
        if (addr.len) memcpy(&a->sin_addr, addr.data + 12, 4);
        else a->sin_addr.s_addr = htonl(INADDR_ANY);
        *len = sizeof *a;
        return 0;
    }
    if (addr.len != 16) return EINVAL;
    struct sockaddr_in6 *a = (struct sockaddr_in6 *)ss;
    a->sin6_family = AF_INET6;
    a->sin6_port = htons((uint16_t)port);
    memcpy(&a->sin6_addr, addr.data, 16);
    *len = sizeof *a;
    return 0;
}

/* A listener on ss. A TCP one has TCP_NODELAY, which Linux copies to each
   accepted socket, so accept needs no setsockopt, and an IPv6 one takes IPv4
   clients unless NET_V6ONLY. NET_SMALL_BUFFERS's two options are copied too:
   SO_RCVBUF, and the TCP_NOTSENT_LOWAT that net_file_lowat sets, with which
   what a client doesn't read waits in the loop, not in the kernel. A Unix
   socket's path is cleared first of a socket a server left there; anything
   else there fails the bind. */
static int32_t net_open_listener(struct sockaddr_storage *ss, socklen_t len, int32_t backlog,
                                 int32_t flags) {
    int fd = socket(ss->ss_family, SOCK_STREAM | SOCK_CLOEXEC |
                    (flags & NET_NONBLOCK ? SOCK_NONBLOCK : 0), 0);
    if (fd < 0) return -errno;
    int one = 1, v6only = (flags & NET_V6ONLY) != 0, rcvbuf = 32768, unsent = 16384;
    int ok = 1;
    if (ss->ss_family == AF_UNIX) {
        struct stat st;
        const char *path = ((struct sockaddr_un *)ss)->sun_path;
        if (lstat(path, &st) == 0 && S_ISSOCK(st.st_mode)) unlink(path);
    } else {
        ok = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one) == 0 &&
             (!(flags & NET_REUSEPORT) ||
              setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one) == 0) &&
             setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one) == 0 &&
             (ss->ss_family != AF_INET6 ||
              setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, sizeof v6only) == 0) &&
             (!(flags & NET_SMALL_BUFFERS) ||
              (setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof rcvbuf) == 0 &&
               setsockopt(fd, IPPROTO_TCP, TCP_NOTSENT_LOWAT, &unsent, sizeof unsent) == 0));
    }
    if (!ok || bind(fd, (struct sockaddr *)ss, len) < 0 || listen(fd, backlog) < 0) {
        int err = errno;
        close(fd);
        return -err;
    }
    return fd;
}

/* Linux has no SO_REUSEPORT for Unix sockets, so with NET_REUSEPORT the
   workers share one per path, as on macOS, each with an fd of its own for
   it. The table holds the listener's own fd, and the last worker's net_close
   closes it and removes the socket's file, once every worker that net_prepare
   opened it for has come. A worker shares one listener at
   most: the loops refuse Config.listeners with a Unix address, and TCP
   listeners have SO_REUSEPORT and aren't shared. */
#define NET_MAX_SHARED 16
static pthread_mutex_t net_shared_lock = PTHREAD_MUTEX_INITIALIZER;
static struct {
    struct sockaddr_un addr;
    int32_t fd, sharers;    /* fd -1: a free entry */
    int32_t awaited;        /* the workers net_prepare opened it for, still to come */
} net_shared[NET_MAX_SHARED];
static int net_shared_count;
static _Thread_local int32_t net_my_lfd = -1;
static _Thread_local int net_my_entry;

/* Closes entry i's listener once nobody shares it or is to; under the lock. */
static void net_shared_done(int i) {
    if (net_shared[i].fd < 0 || net_shared[i].sharers > 0 || net_shared[i].awaited > 0) return;
    close(net_shared[i].fd);
    unlink(net_shared[i].addr.sun_path);
    net_shared[i].fd = -1;
}

/* The calling worker's fd for the listener on ss, or with prepare above 0,
   opens it for that many workers, and returns 0. */
static int32_t net_listen_shared(struct sockaddr_storage *ss, socklen_t len, int32_t backlog,
                                 int32_t flags, int32_t prepare) {
    const struct sockaddr_un *u = (struct sockaddr_un *)ss;
    pthread_mutex_lock(&net_shared_lock);
    int i = 0;
    while (i < net_shared_count &&
           (net_shared[i].fd < 0 || strcmp(net_shared[i].addr.sun_path, u->sun_path) != 0)) i++;
    int32_t r = 0;
    if (i < net_shared_count) {
        if (prepare > 0) r = -EADDRINUSE;
    } else {
        i = 0;
        while (i < net_shared_count && net_shared[i].fd >= 0) i++;
        if (i == NET_MAX_SHARED) {
            r = -ENOBUFS;
        } else {
            r = net_open_listener(ss, len, backlog, flags);
            if (r >= 0) {
                net_shared[i].addr = *u;
                net_shared[i].fd = r;
                net_shared[i].sharers = 0;
                net_shared[i].awaited = prepare;
                if (i == net_shared_count) net_shared_count++;
            }
        }
    }
    if (prepare > 0) {
        pthread_mutex_unlock(&net_shared_lock);
        return r < 0 ? r : 0;
    }
    if (r >= 0) {
        int fd = fcntl(net_shared[i].fd, F_DUPFD_CLOEXEC, 0);
        r = fd < 0 ? -errno : fd;
    }
    if (r >= 0) {
        net_shared[i].sharers++;
        if (net_shared[i].awaited > 0) net_shared[i].awaited--;
        net_my_lfd = r;
        net_my_entry = i;
    }
    pthread_mutex_unlock(&net_shared_lock);
    return r;
}

int32_t net_listen(net_bytes addr, int32_t port, int32_t backlog, int32_t flags) {
    struct sockaddr_storage ss;
    socklen_t len;
    int err = net_sockaddr(addr, port, flags, &ss, &len);
    if (err) return -err;
    if (flags & NET_UNIX && flags & NET_REUSEPORT) return net_listen_shared(&ss, len, backlog, flags, 0);
    int32_t ready = flags & NET_REUSEPORT ? net_prepared_take(SOCK_STREAM, &ss, len) : -1;
    if (ready >= 0) return ready;
    return net_open_listener(&ss, len, backlog, flags);
}

int32_t net_accept(int32_t fd, int32_t flags) {
    int r = accept4(fd, NULL, NULL,
                    SOCK_CLOEXEC | (flags & NET_NONBLOCK ? SOCK_NONBLOCK : 0));
    return r < 0 ? -errno : r;
}

int64_t net_recv(int32_t fd, net_bytes buf) {
    ssize_t r = recv(fd, buf.data, (size_t)buf.len, 0);
    return r < 0 ? -errno : r;
}

/* MSG_NOSIGNAL turns a write to a closed connection into -EPIPE instead of a
   SIGPIPE that would end the process. */
int64_t net_send(int32_t fd, net_bytes data) {
    ssize_t r = send(fd, data.data, (size_t)data.len, MSG_NOSIGNAL);
    return r < 0 ? -errno : r;
}

/* An io_uring ring's direct descriptor, which isn't in the process's table:
   shim/uring.c's UR_DIRECT_FD, and the calls on one that its ring gives the
   thread that owns it (net_direct_ring). */
#define NET_DIRECT_FD (1 << 30)
#define NET_DIRECT(fd) ((fd) >= 0 && ((fd) & NET_DIRECT_FD) && net_direct_close)
static _Thread_local int32_t (*net_direct_close)(int32_t fd);
static _Thread_local int32_t (*net_direct_peer)(int32_t fd, uint8_t *out);
static _Thread_local int32_t (*net_direct_shutdown)(int32_t fd, int32_t how);

void net_direct_ring(int32_t (*close_fd)(int32_t), int32_t (*peer)(int32_t, uint8_t *),
                     int32_t (*shut)(int32_t, int32_t)) {
    net_direct_close = close_fd;
    net_direct_peer = peer;
    net_direct_shutdown = shut;
}

int32_t net_shutdown(int32_t fd, int32_t how) {
    if (NET_DIRECT(fd)) return net_direct_shutdown(fd, how);
    return shutdown(fd, how) < 0 ? -errno : 0;
}

int32_t net_reset(int32_t fd) {
    struct linger l = { 1, 0 };
    if (NET_DIRECT(fd)) return 0;
    return setsockopt(fd, SOL_SOCKET, SO_LINGER, &l, sizeof l) < 0 ? -errno : 0;
}

/* The peers net_conn_peer found, by descriptor, so that a connection's
   later requests and h2 streams make no getpeername: blocks of
   NET_PEER_BLOCK entries, allocated as a descriptor in each first asks, and
   shared by every thread. A connection's descriptor is one worker's from its
   accept to its close; every close of a socket, net_close or the io_uring
   ring's (net_forget_peer), clears its entry before the kernel can give the
   number to another connection, which may be another worker's. The close
   and the accept, system calls, order that hand-over; an entry's fields are
   atomics so that it is no data race in C either, with port stored last and
   loaded first. On x86 these are plain moves. A program that never asks
   allocates no block: it has the 8 KiB table of block pointers, and each
   close a bounds check and a load of a null pointer. Descriptors past the
   blocks ask each time. */
#define NET_PEER_BLOCK 1024
#define NET_PEER_BLOCKS 1024
struct net_kept_peer {
    _Atomic uint32_t addr[4];
    _Atomic int32_t port; /* the port + 1; 0 for none kept */
};
static struct net_kept_peer *_Atomic net_peers[NET_PEER_BLOCKS];

static struct net_kept_peer *net_peer_block(int32_t fd) {
    if (fd < 0 || fd >= NET_PEER_BLOCK * NET_PEER_BLOCKS) return NULL;
    return atomic_load_explicit(&net_peers[fd / NET_PEER_BLOCK], memory_order_acquire);
}

void net_forget_peer(int32_t fd) {
    struct net_kept_peer *b = net_peer_block(fd);
    if (b) atomic_store_explicit(&b[fd % NET_PEER_BLOCK].port, 0, memory_order_release);
}

/* A worker's fd for a shared Unix socket goes back to the table (above). */
int32_t net_close(int32_t fd) {
    if (NET_DIRECT(fd)) return net_direct_close(fd);
    net_forget_peer(fd);
    if (fd == net_my_lfd) {
        pthread_mutex_lock(&net_shared_lock);
        net_shared[net_my_entry].sharers--;
        net_shared_done(net_my_entry);
        pthread_mutex_unlock(&net_shared_lock);
        net_my_lfd = -1;
    }
    return close(fd) < 0 ? -errno : 0;
}

/* The peer of connected socket fd: its address into out[..16], an IPv4 one
   as IPv4-mapped IPv6 (::ffff:a.b.c.d), and its port as the result. */
int32_t net_peer(int32_t fd, net_bytes out) {
    struct sockaddr_storage ss;
    socklen_t len = sizeof ss;
    if (out.len < 16) return -EINVAL;
    if (NET_DIRECT(fd)) return net_direct_peer(fd, out.data);
    if (getpeername(fd, (struct sockaddr *)&ss, &len) < 0) return -errno;
    if (ss.ss_family == AF_INET) {
        struct sockaddr_in *a = (struct sockaddr_in *)&ss;
        memset(out.data, 0, 10);
        out.data[10] = out.data[11] = 0xff;
        memcpy(out.data + 12, &a->sin_addr, 4);
        return ntohs(a->sin_port);
    }
    if (ss.ss_family == AF_INET6) {
        struct sockaddr_in6 *a = (struct sockaddr_in6 *)&ss;
        memcpy(out.data, &a->sin6_addr, 16);
        return ntohs(a->sin6_port);
    }
    return -EAFNOSUPPORT;
}

/* net_peer for a connection the loop holds, whose close is net_close's or
   the ring's: a getpeername the first time, then kept (net_peers). */
int32_t net_conn_peer(int32_t fd, net_bytes out) {
    struct net_kept_peer *b = net_peer_block(fd);
    if (b && out.len >= 16) {
        struct net_kept_peer *k = &b[fd % NET_PEER_BLOCK];
        int32_t port = atomic_load_explicit(&k->port, memory_order_acquire);
        if (port) {
            for (int i = 0; i < 4; i++) {
                uint32_t w = atomic_load_explicit(&k->addr[i], memory_order_relaxed);
                memcpy(out.data + 4 * i, &w, 4);
            }
            return port - 1;
        }
    }
    int32_t port = net_peer(fd, out);
    if (port < 0 || NET_DIRECT(fd) || fd >= NET_PEER_BLOCK * NET_PEER_BLOCKS) return port;
    if (!b) {
        struct net_kept_peer *fresh = calloc(NET_PEER_BLOCK, sizeof *fresh), *none = NULL;
        if (!fresh) return port;
        if (atomic_compare_exchange_strong_explicit(&net_peers[fd / NET_PEER_BLOCK], &none, fresh,
                                                    memory_order_acq_rel, memory_order_acquire)) {
            b = fresh;
        } else {
            free(fresh);
            b = none;
        }
    }
    struct net_kept_peer *k = &b[fd % NET_PEER_BLOCK];
    for (int i = 0; i < 4; i++) {
        uint32_t w;
        memcpy(&w, out.data + 4 * i, 4);
        atomic_store_explicit(&k->addr[i], w, memory_order_relaxed);
    }
    atomic_store_explicit(&k->port, port + 1, memory_order_release);
    return port;
}

/* The local port of socket fd, as bound. */
int32_t net_port(int32_t fd) {
    struct sockaddr_storage ss;
    socklen_t len = sizeof ss;
    if (getsockname(fd, (struct sockaddr *)&ss, &len) < 0) return -errno;
    if (ss.ss_family == AF_INET) return ntohs(((struct sockaddr_in *)&ss)->sin_port);
    if (ss.ss_family == AF_INET6) return ntohs(((struct sockaddr_in6 *)&ss)->sin6_port);
    return -EAFNOSUPPORT;
}

/* ---- UDP, for QUIC (h3.goose) ---- */

/* A datagram's peer, as sys.goose's UdpPeer: its socket address, as the
   kernel gave it, that address's length, and the local address. */
typedef struct { int32_t len; uint8_t addr[28]; uint8_t local[16]; } net_udp_peer;
typedef struct { net_udp_peer *data; int64_t len; } net_udp_peers;
typedef struct { int32_t *data; int64_t len; } net_i32s;
_Static_assert(sizeof(net_udp_peer) == 48 && sizeof(struct sockaddr_in6) <= 28, "UdpPeer's layout");

/* The most datagrams one call takes or gives, and the most segments one
   UDP_SEGMENT send carries, the kernel's UDP_MAX_SEGMENTS. */
#define NET_UDP_BATCH 64
#define NET_GSO_SEGMENTS 64
#ifndef UDP_SEGMENT
#define UDP_SEGMENT 103
#endif

/* Whether ss is every address, whose socket asks the kernel which one each
   datagram came to: a client takes an answer from no other. */
static int net_any_address(const struct sockaddr_storage *ss) {
    if (ss->ss_family == AF_INET) return ((const struct sockaddr_in *)ss)->sin_addr.s_addr == htonl(INADDR_ANY);
    return ss->ss_family == AF_INET6 && IN6_IS_ADDR_UNSPECIFIED(&((const struct sockaddr_in6 *)ss)->sin6_addr);
}

/* A non-blocking UDP socket bound to what addr, port, and flags name, as
   net_listen's do, with SO_REUSEPORT under NET_REUSEPORT, so that each
   worker has its own and the kernel keeps a peer's datagrams on one. Its
   buffers are asked for at 4 MB, which the kernel caps at net.core's
   rmem_max and wmem_max, and its datagrams aren't fragmented (RFC 9000,
   section 14). */
static int32_t net_open_udp(const struct sockaddr_storage *ss, socklen_t len, int32_t flags) {
    int fd = socket(ss->ss_family, SOCK_DGRAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (fd < 0) return -errno;
    int one = 1, v6only = (flags & NET_V6ONLY) != 0, size = 4 << 20, pmtu = IP_PMTUDISC_PROBE;
    int ok = (!(flags & NET_REUSEPORT) || setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one) == 0) &&
             (ss->ss_family != AF_INET6 || setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, sizeof v6only) == 0);
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, sizeof size);
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof size);
    /* An IPv6 socket that isn't V6ONLY sends IPv4 datagrams too, which take
       IPv4's setting. */
    setsockopt(fd, IPPROTO_IP, IP_MTU_DISCOVER, &pmtu, sizeof pmtu);
    if (ss->ss_family == AF_INET6) setsockopt(fd, IPPROTO_IPV6, IPV6_MTU_DISCOVER, &pmtu, sizeof pmtu);
    if (net_any_address(ss)) {
        if (ss->ss_family == AF_INET6) setsockopt(fd, IPPROTO_IPV6, IPV6_RECVPKTINFO, &one, sizeof one);
        else setsockopt(fd, IPPROTO_IP, IP_PKTINFO, &one, sizeof one);
    }
    if (!ok || bind(fd, (const struct sockaddr *)ss, len) < 0) {
        int e = errno;
        close(fd);
        return -e;
    }
    return fd;
}

/* Asks for size bytes for each of fd's buffers. Returns what the two may hold
   together, as the system counts it: Linux doubles what's asked, for its own
   overhead, and caps it at net.core's rmem_max and wmem_max. */
int64_t net_udp_buffers(int32_t fd, int32_t size) {
    static const int which[2] = {SO_RCVBUF, SO_SNDBUF};
    int64_t sum = 0;
    for (int i = 0; i < 2; i++) {
        int got = 0;
        socklen_t len = sizeof got;
        setsockopt(fd, SOL_SOCKET, which[i], &size, sizeof size);
        sum += getsockopt(fd, SOL_SOCKET, which[i], &got, &len) == 0 ? got : size;
    }
    return sum;
}

int32_t net_udp_open(net_bytes addr, int32_t port, int32_t flags) {
    struct sockaddr_storage ss;
    socklen_t len;
    int err = net_sockaddr(addr, port, flags & ~NET_UNIX, &ss, &len);
    if (err) return -err;
    int32_t ready = flags & NET_REUSEPORT ? net_prepared_take(SOCK_DGRAM, &ss, len) : -1;
    return ready >= 0 ? ready : net_open_udp(&ss, len, flags);
}

/* Whether ss can be bound by one socket alone: 0, or -errno. SO_REUSEPORT
   would let another process of the same user share the port, so the socket
   that tries has none. A TCP one has SO_REUSEADDR, which binds beside
   connections in TIME_WAIT but not beside a listener; between UDP sockets it
   shares the port. It only binds: listening, it would take a client in and
   then reset it. */
static int32_t net_bind_alone(const struct sockaddr_storage *ss, socklen_t len, int type, int32_t flags) {
    int fd = socket(ss->ss_family, type | SOCK_CLOEXEC, 0);
    if (fd < 0) return -errno;
    int one = 1, v6only = (flags & NET_V6ONLY) != 0;
    int ok = (type != SOCK_STREAM || setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one) == 0) &&
             (ss->ss_family != AF_INET6 ||
              setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, sizeof v6only) == 0) &&
             bind(fd, (const struct sockaddr *)ss, len) == 0;
    int32_t r = ok ? 0 : -errno;
    close(fd);
    return r;
}

/* Opens the sockets of workers loops on addr and port ahead of them
   (src/sys.goose). */
int32_t net_prepare(net_bytes addr, int32_t port, int32_t backlog, int32_t flags, int32_t workers) {
    struct sockaddr_storage ss;
    socklen_t len;
    int err = net_sockaddr(addr, port, flags, &ss, &len);
    if (err) return -err;
    if (flags & NET_UNIX) return net_listen_shared(&ss, len, backlog, flags, workers);
    int type = flags & NET_UDP ? SOCK_DGRAM : SOCK_STREAM;
    int32_t r = net_bind_alone(&ss, len, type, flags);
    for (int32_t i = 0; r >= 0 && i < workers; i++) {
        r = type == SOCK_DGRAM ? net_open_udp(&ss, len, flags) : net_open_listener(&ss, len, backlog, flags);
        if (r >= 0 && !net_prepared_put(type, &ss, len, r)) {
            close(r);
            r = -ENOMEM;
        }
        if (r < 0) net_prepared_close(type, &ss, len);
    }
    return r < 0 ? r : 0;
}

/* Closes what net_prepare opened there that no loop has taken, or with a port
   below 0 everywhere. */
void net_unprepare(net_bytes addr, int32_t port, int32_t flags) {
    struct sockaddr_storage ss;
    socklen_t len;
    int all = port < 0;
    if (!all && net_sockaddr(addr, port, flags, &ss, &len)) return;
    if (all || flags & NET_UNIX) {
        pthread_mutex_lock(&net_shared_lock);
        for (int i = 0; i < net_shared_count; i++) {
            if (!all && strcmp(net_shared[i].addr.sun_path, ((struct sockaddr_un *)&ss)->sun_path) != 0) continue;
            net_shared[i].awaited = 0;
            net_shared_done(i);
        }
        pthread_mutex_unlock(&net_shared_lock);
        if (!all) return;
    }
    net_prepared_close(flags & NET_UDP ? SOCK_DGRAM : SOCK_STREAM, all ? NULL : &ss, all ? 0 : len);
}

/* Room for a datagram's local address among its control messages. */
#define NET_PKTINFO_SPACE CMSG_SPACE(sizeof(struct in6_pktinfo))

/* The address of this machine that m came to, into local, or zeros where the
   kernel didn't say. */
static void net_udp_local(struct msghdr *m, uint8_t *local) {
    memset(local, 0, 16);
    for (struct cmsghdr *cm = CMSG_FIRSTHDR(m); cm; cm = CMSG_NXTHDR(m, cm)) {
        if (cm->cmsg_level == IPPROTO_IPV6 && cm->cmsg_type == IPV6_PKTINFO) {
            struct in6_pktinfo info;
            memcpy(&info, CMSG_DATA(cm), sizeof info);
            memcpy(local, &info.ipi6_addr, 16);
        } else if (cm->cmsg_level == IPPROTO_IP && cm->cmsg_type == IP_PKTINFO) {
            struct in_pktinfo info;
            memcpy(&info, CMSG_DATA(cm), sizeof info);
            if (info.ipi_spec_dst.s_addr == 0) continue;
            local[10] = local[11] = 0xff;
            memcpy(local + 12, &info.ipi_spec_dst, 4);
        }
    }
}

/* Writes at cm the control message that has a datagram to p go from
   p->local, and returns the room it takes, or 0 where that isn't known.
   An IPv6 socket's is IPv6's, for an IPv4-mapped peer too. The interface
   stays 0: one named would override the route, and a link-local peer's
   address names its own. */
static size_t net_udp_from(struct cmsghdr *cm, const net_udp_peer *p) {
    static const uint8_t none[16];
    if (memcmp(p->local, none, 16) == 0) return 0;
    if (((const struct sockaddr *)p->addr)->sa_family == AF_INET) {
        struct in_pktinfo info = { .ipi_ifindex = 0 };
        memcpy(&info.ipi_spec_dst, p->local + 12, 4);
        cm->cmsg_level = IPPROTO_IP;
        cm->cmsg_type = IP_PKTINFO;
        cm->cmsg_len = CMSG_LEN(sizeof info);
        memcpy(CMSG_DATA(cm), &info, sizeof info);
        return CMSG_SPACE(sizeof info);
    }
    struct in6_pktinfo info = { .ipi6_ifindex = 0 };
    memcpy(&info.ipi6_addr, p->local, 16);
    cm->cmsg_level = IPPROTO_IPV6;
    cm->cmsg_type = IPV6_PKTINFO;
    cm->cmsg_len = CMSG_LEN(sizeof info);
    memcpy(CMSG_DATA(cm), &info, sizeof info);
    return CMSG_SPACE(sizeof info);
}

/* Receives up to sizes.len datagrams, each into its slot bytes of buf, from
   slot * i: their sizes into sizes, and their peers into peers, which must be
   as long. A datagram longer than its slot is cut short, and its size given
   as 0. Returns how many, or -errno: EAGAIN once none waits. */
int32_t net_udp_recv(int32_t fd, net_bytes buf, int32_t slot, net_i32s sizes, net_udp_peers peers) {
    int64_t n = sizes.len < peers.len ? sizes.len : peers.len;
    if (slot <= 0) return -EINVAL;
    if (n > buf.len / slot) n = buf.len / slot;
    if (n > NET_UDP_BATCH) n = NET_UDP_BATCH;
    if (n <= 0) return -EINVAL;
    struct mmsghdr msgs[NET_UDP_BATCH];
    struct iovec iov[NET_UDP_BATCH];
    _Alignas(struct cmsghdr) char cbuf[NET_UDP_BATCH][NET_PKTINFO_SPACE];
    memset(msgs, 0, sizeof(struct mmsghdr) * (size_t)n);
    for (int64_t i = 0; i < n; i++) {
        iov[i].iov_base = buf.data + i * slot;
        iov[i].iov_len = (size_t)slot;
        msgs[i].msg_hdr.msg_name = peers.data[i].addr;
        msgs[i].msg_hdr.msg_namelen = sizeof peers.data[i].addr;
        msgs[i].msg_hdr.msg_iov = &iov[i];
        msgs[i].msg_hdr.msg_iovlen = 1;
        msgs[i].msg_hdr.msg_control = cbuf[i];
        msgs[i].msg_hdr.msg_controllen = sizeof cbuf[i];
    }
    int r;
    do r = recvmmsg(fd, msgs, (unsigned)n, MSG_DONTWAIT, NULL);
    while (r < 0 && errno == EINTR);
    if (r < 0) return -errno;
    for (int i = 0; i < r; i++) {
        sizes.data[i] = (msgs[i].msg_hdr.msg_flags & MSG_TRUNC) ? 0 : (int32_t)msgs[i].msg_len;
        peers.data[i].len = (int32_t)msgs[i].msg_hdr.msg_namelen;
        net_udp_local(&msgs[i].msg_hdr, peers.data[i].local);
    }
    return r;
}

/* Sends the datagrams that lie end to end in buf, sizes.len of them, each to
   its peer in peers, from the local address there. With gso, a run of
   datagrams to one peer from one address, each as long as the first but the
   last, which may be shorter, goes as one send with UDP_SEGMENT. Returns how
   many datagrams the kernel took, in order, or -errno for none: EAGAIN when
   the socket's buffer is full, and EINVAL or EIO where the kernel or the
   device can't segment, when the caller sends again without gso. */
int32_t net_udp_send(int32_t fd, net_bytes buf, net_i32s sizes, net_udp_peers peers, uint8_t gso) {
    struct mmsghdr msgs[NET_UDP_BATCH];
    struct iovec iov[NET_UDP_BATCH];
    _Alignas(struct cmsghdr) char cbuf[NET_UDP_BATCH][CMSG_SPACE(sizeof(uint16_t)) + NET_PKTINFO_SPACE];
    int counts[NET_UDP_BATCH];
    int64_t i = 0, at = 0;
    int32_t total = 0;
    if (sizes.len > peers.len) return -EINVAL;
    while (i < sizes.len) {
        int m = 0;
        while (m < NET_UDP_BATCH && i < sizes.len) {
            int64_t first = i, seg = sizes.data[i], len = 0;
            net_udp_peer *p = &peers.data[i];
            do {
                len += sizes.data[i];
                i++;
            } while (gso && i < sizes.len && i - first < NET_GSO_SEGMENTS && sizes.data[i - 1] == seg &&
                     sizes.data[i] <= seg && len + sizes.data[i] <= 65000 && peers.data[i].len == p->len &&
                     memcmp(peers.data[i].addr, p->addr, (size_t)p->len) == 0 &&
                     memcmp(peers.data[i].local, p->local, sizeof p->local) == 0);
            if (at + len > buf.len) return -EINVAL;
            memset(&msgs[m], 0, sizeof msgs[m]);
            iov[m].iov_base = buf.data + at;
            iov[m].iov_len = (size_t)len;
            msgs[m].msg_hdr.msg_name = p->addr;
            msgs[m].msg_hdr.msg_namelen = (socklen_t)p->len;
            msgs[m].msg_hdr.msg_iov = &iov[m];
            msgs[m].msg_hdr.msg_iovlen = 1;
            counts[m] = (int)(i - first);
            /* What isn't used of cbuf stays out of the length: the kernel
               refuses an empty control message. */
            size_t used = net_udp_from((struct cmsghdr *)cbuf[m], p);
            if (counts[m] > 1) {
                struct cmsghdr *cm = (struct cmsghdr *)(cbuf[m] + used);
                cm->cmsg_level = SOL_UDP;
                cm->cmsg_type = UDP_SEGMENT;
                cm->cmsg_len = CMSG_LEN(sizeof(uint16_t));
                uint16_t s = (uint16_t)seg;
                memcpy(CMSG_DATA(cm), &s, sizeof s);
                used += CMSG_SPACE(sizeof s);
            }
            if (used > 0) {
                msgs[m].msg_hdr.msg_control = cbuf[m];
                msgs[m].msg_hdr.msg_controllen = used;
            }
            at += len;
            m++;
        }
        int done = 0;
        while (done < m) {
            int r = sendmmsg(fd, msgs + done, (unsigned)(m - done), 0);
            if (r < 0) {
                if (errno == EINTR) continue;
                return total > 0 ? total : -errno;
            }
            for (int k = done; k < done + r; k++) total += counts[k];
            done += r;
        }
    }
    return total;
}

/* A non-blocking socket connecting to what addr, port, and NET_UNIX in flags
   name, as net_listen's do, but for an empty addr, which names no peer. A TCP
   one has TCP_NODELAY, as libpq's has. Returns the fd once connect has
   started or finished; net_connected says which, and how it ended. */
int32_t net_connect(net_bytes addr, int32_t port, int32_t flags) {
    struct sockaddr_storage ss;
    socklen_t len;
    if (addr.len == 0) return -EINVAL;
    int err = net_sockaddr(addr, port, flags & NET_UNIX, &ss, &len);
    if (err) return -err;
    int fd = socket(ss.ss_family, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (fd < 0) return -errno;
    int one = 1;
    if ((ss.ss_family != AF_UNIX && setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one) < 0) ||
        (connect(fd, (struct sockaddr *)&ss, len) < 0 && errno != EINPROGRESS)) {
        err = errno;
        close(fd);
        return -err;
    }
    return fd;
}

/* The addresses name has, from getaddrinfo, in its order: each 16 bytes
   into out, an IPv4 one IPv4-mapped, as net_connect takes them, at most
   cap / 16. Returns how many, or -ENOENT for a name with no address, -EAGAIN
   for a lookup that failed for now, or -EINVAL. */
static int32_t net_lookup_now(const char *name, uint8_t *out, int64_t cap) {
    struct addrinfo hints = { .ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM, .ai_flags = AI_ADDRCONFIG };
    struct addrinfo *list;
    int r = getaddrinfo(name, NULL, &hints, &list);
    if (r == EAI_SYSTEM) return -errno;
    if (r == EAI_AGAIN || r == EAI_FAIL) return -EAGAIN;
    if (r == EAI_NONAME || r == EAI_NODATA) return -ENOENT;
    if (r) return -EINVAL;
    int32_t n = 0;
    for (struct addrinfo *a = list; a && (int64_t)(n + 1) * 16 <= cap; a = a->ai_next) {
        uint8_t *p = out + n * 16;
        if (a->ai_family == AF_INET) {
            memset(p, 0, 10);
            p[10] = p[11] = 0xff;
            memcpy(p + 12, &((struct sockaddr_in *)a->ai_addr)->sin_addr, 4);
            n++;
        } else if (a->ai_family == AF_INET6) {
            memcpy(p, &((struct sockaddr_in6 *)a->ai_addr)->sin6_addr, 16);
            n++;
        }
    }
    freeaddrinfo(list);
    return n ? n : -ENOENT;
}

/* A lookup on a thread of its own, which its caller can stop waiting for:
   getaddrinfo has no time limit, and can't be stopped. The caller and the
   thread each hold a reference, and the last to let go frees it. */
struct net_lookup {
    pthread_mutex_t lock;
    pthread_cond_t ended;
    int refs, done;
    int32_t result;
    char name[256];
    int64_t cap;
    uint8_t out[];
};

/* Drops a reference to l, whose lock the caller holds, and unlocks it. */
static void net_lookup_release(struct net_lookup *l) {
    int last = --l->refs == 0;
    pthread_mutex_unlock(&l->lock);
    if (!last) return;
    pthread_cond_destroy(&l->ended);
    pthread_mutex_destroy(&l->lock);
    free(l);
}

/* The lookup threads running in the process, those left by calls that timed
   out included. */
static atomic_int net_lookups;

static void *net_lookup_run(void *arg) {
    struct net_lookup *l = arg;
    int32_t r = net_lookup_now(l->name, l->out, l->cap);
    pthread_mutex_lock(&l->lock);
    l->result = r;
    l->done = 1;
    pthread_cond_signal(&l->ended);
    net_lookup_release(l);
    atomic_fetch_sub(&net_lookups, 1);
    return NULL;
}

/* The addresses host names, as net_lookup_now gives them, into out, or
   -EINVAL for text that can't be a name. With ms -1, it blocks for as long
   as the lookup takes. Otherwise the lookup runs on a thread of its own, and
   after ms milliseconds the call returns -ETIMEDOUT and leaves the thread to
   end alone; -EAGAIN when no thread could start, or threads are running
   already. */
int32_t net_resolve(net_bytes host, net_bytes out, int32_t ms, int32_t threads) {
    char name[256];
    if (host.len <= 0 || host.len >= (int64_t)sizeof name || memchr(host.data, 0, (size_t)host.len))
        return -EINVAL;
    memcpy(name, host.data, (size_t)host.len);
    name[host.len] = 0;
    if (ms < 0) return net_lookup_now(name, out.data, out.len);
    if (atomic_fetch_add(&net_lookups, 1) >= threads) {
        atomic_fetch_sub(&net_lookups, 1);
        return -EAGAIN;
    }
    struct net_lookup *l = calloc(1, sizeof *l + (size_t)out.len);
    if (!l) {
        atomic_fetch_sub(&net_lookups, 1);
        return -ENOMEM;
    }
    memcpy(l->name, name, sizeof name);
    l->cap = out.len;
    l->refs = 2;
    pthread_condattr_t ca;
    pthread_condattr_init(&ca);
    pthread_condattr_setclock(&ca, CLOCK_MONOTONIC);
    pthread_mutex_init(&l->lock, NULL);
    pthread_cond_init(&l->ended, &ca);
    pthread_condattr_destroy(&ca);
    struct timespec until;
    clock_gettime(CLOCK_MONOTONIC, &until);
    until.tv_sec += ms / 1000;
    until.tv_nsec += (long)(ms % 1000) * 1000000;
    if (until.tv_nsec >= 1000000000) {
        until.tv_sec++;
        until.tv_nsec -= 1000000000;
    }
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_t t;
    int started = pthread_create(&t, &attr, net_lookup_run, l) == 0;
    pthread_attr_destroy(&attr);
    if (!started) atomic_fetch_sub(&net_lookups, 1);
    pthread_mutex_lock(&l->lock);
    if (!started) l->refs = 1;
    while (started && !l->done) {
        if (pthread_cond_timedwait(&l->ended, &l->lock, &until) == ETIMEDOUT) break;
    }
    int32_t r = l->done ? l->result : started ? -ETIMEDOUT : -EAGAIN;
    if (r > 0) memcpy(out.data, l->out, (size_t)r * 16);
    net_lookup_release(l);
    return r;
}

/* How net_connect's connect on fd ended: 0 once connected, -EINPROGRESS
   while it goes on, or its error, which SO_ERROR gives once: a second call
   after a failure finds the socket unconnected and returns -ENOTCONN. */
int32_t net_connected(int32_t fd) {
    int err = 0;
    socklen_t len = sizeof err;
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) < 0) return -errno;
    if (err) return -err;
    struct sockaddr_storage ss;
    len = sizeof ss;
    if (getpeername(fd, (struct sockaddr *)&ss, &len) == 0) return 0;
    if (errno != ENOTCONN) return -errno;
    /* A connect still going on leaves the socket unwritable. */
    struct pollfd p = { .fd = fd, .events = POLLOUT };
    return poll(&p, 1, 0) == 0 ? -EINPROGRESS : -ENOTCONN;
}

/* Waits up to ms (-1: no limit) for fd to be ready for events, epoll's IN
   and OUT bits, which poll's share on Linux. Returns the bits it is ready
   for, with ERR and HUP, or 0 at the time limit; EINTR is 0 too, and the
   caller waits again for what's left of its limit. */
int32_t net_poll(int32_t fd, uint32_t events, int32_t ms) {
    struct pollfd p = { .fd = fd, .events = (short)(events & (POLLIN | POLLOUT)) };
    int n = poll(&p, 1, ms);
    if (n < 0) return errno == EINTR ? 0 : -errno;
    return n > 0 ? p.revents : 0;
}

/* The epoll instance of the loop the calling thread runs, which net_arm adds
   to: epoll_loop sets it while it runs, and -1 after. */
static _Thread_local int32_t net_loop_ep = -1;

void net_loop_bind(int32_t ep) {
    net_loop_ep = ep;
}

/* How the ring the calling thread runs arms a socket, disarms a key, and
   drops a socket's arms, if it runs one: shim/uring.c's ur_bind sets them,
   for io_uring or its emulation, so a program without uring.c, such as a
   mail test, links. */
static _Thread_local int32_t (*net_loop_arm)(int32_t fd, uint32_t events, uint64_t tag);
static _Thread_local void (*net_loop_disarm)(uint64_t tag);
static _Thread_local void (*net_loop_unarm)(int32_t fd);

void net_loop_ring(int32_t (*arm)(int32_t fd, uint32_t events, uint64_t tag), void (*disarm)(uint64_t tag),
                   void (*unarm)(int32_t fd)) {
    net_loop_arm = arm;
    net_loop_disarm = disarm;
    net_loop_unarm = unarm;
}

/* Cancels what net_arm armed for tag on the calling thread's ring: io_uring's
   poll would hold the socket open, and the emulation drops its record. Nothing
   on epoll: closing a socket takes it out of the poller. */
void net_disarm(uint64_t tag) {
    if (net_loop_disarm) net_loop_disarm(tag);
}

/* Drops what net_arm armed for fd on the calling thread's io_uring ring,
   before fd closes. Nothing elsewhere: closing it takes it out of the
   poller. */
void net_unarm(int32_t fd) {
    if (net_loop_unarm) net_loop_unarm(fd);
}

/* Watches fd on epoll instance ep for events once: its next event carries
   tag, and then fd raises none until it is armed again. Level-triggered, so
   a socket ready already raises it at once. */
int32_t net_arm_on(int32_t ep, int32_t fd, uint32_t events, uint64_t tag) {
    struct epoll_event ev = { .events = (events & (EPOLLIN | EPOLLOUT)) | EPOLLRDHUP | EPOLLONESHOT,
                              .data.u64 = tag };
    if (epoll_ctl(ep, EPOLL_CTL_MOD, fd, &ev) == 0) return 0;
    if (errno != ENOENT) return -errno;
    return epoll_ctl(ep, EPOLL_CTL_ADD, fd, &ev) < 0 ? -errno : 0;
}

/* net_arm_on the calling thread's epoll loop, or on its ring (net_loop_arm).
   -ENOSYS on a thread that runs neither. */
int32_t net_arm(int32_t fd, uint32_t events, uint64_t tag) {
    if (net_loop_ep < 0) return net_loop_arm ? net_loop_arm(fd, events, tag) : -ENOSYS;
    return net_arm_on(net_loop_ep, fd, events, tag);
}

int32_t net_epoll_create(void) {
    int r = epoll_create1(EPOLL_CLOEXEC);
    return r < 0 ? -errno : r;
}

int32_t net_epoll_ctl(int32_t ep, int32_t op, int32_t fd, uint32_t events, uint64_t tag) {
    struct epoll_event ev;
    ev.events = events;
    ev.data.u64 = tag;
    return epoll_ctl(ep, op, fd, &ev) < 0 ? -errno : 0;
}

/* The kernel's struct epoll_event is packed on x86-64 and padded to 16 bytes
   on arm64, so the kernel writes into a local array of it and the events are
   copied out into sys::PollEvent, whose layout is the same everywhere. */
int32_t net_epoll_wait(int32_t ep, net_events out, int32_t timeout_ms) {
    struct epoll_event kev[NET_MAX_EVENTS];
    int max = out.len < NET_MAX_EVENTS ? (int)out.len : NET_MAX_EVENTS;
    int n = epoll_wait(ep, kev, max, timeout_ms);
    if (n < 0) return -errno;
    for (int i = 0; i < n; i++) {
        out.data[i].events = kev[i].events;
        out.data[i].tag = kev[i].data.u64;
    }
    return n;
}

/* The loops' timers fall due by this clock, so it's the precise one, read
   through the vDSO once per pass: the coarse clock is the last scheduler
   tick, 1 to 4 ms old by the kernel's HZ, and made a timer that late. The
   wall clock, read for whole seconds, stays coarse. */
int64_t net_clock_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

int64_t net_time_s(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME_COARSE, &ts);
    return (int64_t)ts.tv_sec;
}

/* Blocks SIGPIPE in the loop's thread: sendfile, unlike send, has no
   MSG_NOSIGNAL, and a client that leaves mid-file would kill the process. A
   blocked SIGPIPE raised by the thread's own call stays pending, harmless. */
void net_worker_start(void) {
    sigset_t s;
    sigemptyset(&s);
    sigaddset(&s, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &s, NULL);
}

/* All of data to fd, with SIGPIPE blocked in the calling thread, as the
   loops' threads have it, so that a closed pipe gives -EPIPE. A write that
   takes nothing, which write(2) allows, is -EIO rather than a spin. An
   error after some of data went returns how much did, as write(2) does. */
int64_t net_write_fd(int32_t fd, net_bytes data) {
    sigset_t s;
    sigemptyset(&s);
    sigaddset(&s, SIGPIPE);
    int err = pthread_sigmask(SIG_BLOCK, &s, NULL);
    if (err) return -err;
    int64_t done = 0;
    while (done < data.len) {
        ssize_t r = write(fd, data.data + done, (size_t)(data.len - done));
        if (r < 0) {
            if (errno == EINTR) continue;
            return done > 0 ? done : -errno;
        }
        if (r == 0) return done > 0 ? done : -EIO;
        done += r;
    }
    return done;
}

int32_t net_default_workers(void) {
    return 0;
}

/* Raises the soft RLIMIT_NOFILE to need, or to the hard limit where that is
   lower, and never lowers it. */
int64_t net_raise_open_files(int64_t need) {
    if (need < 0) return -EINVAL;
    struct rlimit l;
    if (getrlimit(RLIMIT_NOFILE, &l) < 0) return -errno;
    rlim_t want = (rlim_t)need;
    if (l.rlim_max != RLIM_INFINITY && want > l.rlim_max) want = l.rlim_max;
    if (l.rlim_cur != RLIM_INFINITY && want > l.rlim_cur) {
        l.rlim_cur = want;
        if (setrlimit(RLIMIT_NOFILE, &l) < 0) return -errno;
    }
    return l.rlim_cur == RLIM_INFINITY || l.rlim_cur > INT64_MAX ? INT64_MAX : (int64_t)l.rlim_cur;
}

/* Writes the C library's text for an errno value into out, cut to fit, and
   returns its length. */
int64_t net_strerror(int64_t err, net_bytes out) {
    const char *s = strerror((int)err);
    size_t n = strlen(s);
    if (n > (size_t)out.len) n = (size_t)out.len;
    memcpy(out.data, s, n);
    return (int64_t)n;
}

/* How many times net_stop has run in the process. A loop reads it at its
   start and once a pass, and ends once it isn't 0. Sequentially consistent,
   as the wakers' list is (shim/mail.c), so that a loop listing its waker and a
   stop can't each miss the other. A signal handler may call net_stop:
   a lock-free atomic add is async-signal-safe, and so is the eventfd write
   that each loop's waker gets (shim/mail.c), which makes the stop
   immediate. */
static _Atomic int64_t net_stop_count;

void net_stop_wake_all(void);

void net_stop(void) {
    atomic_fetch_add(&net_stop_count, 1);
    net_stop_wake_all();
}

/* A waker, which shim/mail.c's boxes wake their owner with: an eventfd. On a
   loop's epoll instance ep it's registered edge-triggered with tag, and every
   wake raises a new edge, so the loop needn't read it. With ep -1 it's the
   waker's own, for net_waker_wait, or for shim/uring.c to poll. Any thread
   may wake it. */
struct net_waker { int fd, ep; };

int64_t net_waker(int32_t ep, uint64_t tag) {
    struct net_waker *w = malloc(sizeof *w);
    if (!w) return -ENOMEM;
    w->ep = ep;
    w->fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    if (w->fd < 0) {
        int err = errno;
        free(w);
        return -err;
    }
    if (ep >= 0) {
        struct epoll_event ev = { .events = EPOLLIN | EPOLLET, .data.u64 = tag };
        if (epoll_ctl(ep, EPOLL_CTL_ADD, w->fd, &ev) < 0) {
            int err = errno;
            close(w->fd);
            free(w);
            return -err;
        }
    }
    return (int64_t)(intptr_t)w;
}

/* The eventfd, for shim/uring.c. */
int32_t net_waker_fd(int64_t h) {
    return ((struct net_waker *)(intptr_t)h)->fd;
}

void net_waker_wake(int64_t h) {
    struct net_waker *w = (struct net_waker *)(intptr_t)h;
    uint64_t one = 1;
    ssize_t r = write(w->fd, &one, sizeof one);
    (void)r;   /* EAGAIN only once the count nears 2^64: it's readable then */
}

/* Empties the eventfd's count. */
void net_waker_clear(int64_t h) {
    struct net_waker *w = (struct net_waker *)(intptr_t)h;
    uint64_t n;
    ssize_t r = read(w->fd, &n, sizeof n);
    (void)r;
}

/* Waits up to ms (-1: no limit) for a wake of a waker of its own. Returns 1
   for a wake, which it takes, and 0 at the time limit. */
int32_t net_waker_wait(int64_t h, int32_t ms) {
    struct net_waker *w = (struct net_waker *)(intptr_t)h;
    struct pollfd p = { .fd = w->fd, .events = POLLIN };
    int n = poll(&p, 1, ms);
    if (n < 0) return errno == EINTR ? 0 : -errno;
    if (n > 0) net_waker_clear(h);
    return n > 0;
}

/* A waker on a loop's epoll instance is closed before the instance. */
void net_waker_close(int64_t h) {
    struct net_waker *w = (struct net_waker *)(intptr_t)h;
    if (w->ep >= 0) epoll_ctl(w->ep, EPOLL_CTL_DEL, w->fd, NULL);
    close(w->fd);
    free(w);
}

int64_t net_stops(void) {
    return atomic_load(&net_stop_count);
}

static void net_on_signal(int sig) {
    (void)sig;
    net_stop();
}

/* Makes SIGTERM and SIGINT call net_stop instead of ending the process. */
int32_t net_stop_on_signals(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = net_on_signal;
    sigemptyset(&sa.sa_mask);
    if (sigaction(SIGTERM, &sa, NULL) < 0 || sigaction(SIGINT, &sa, NULL) < 0) return -errno;
    return 0;
}

#define ERR(e) (e)

/* path as a C string in p, or -code. */
static int64_t file_cpath(net_bytes path, char p[4096]) {
    if (path.len >= 4096) return -ERR(ENAMETOOLONG);
    if (memchr(path.data, 0, (size_t)path.len)) return -ERR(ENOENT);
    memcpy(p, path.data, (size_t)path.len);
    p[path.len] = 0;
    return 0;
}

/* Writes st's size to info[0], its modification time in seconds since the
   epoch to info[1], and, where info has room, that time's nanoseconds to
   info[2] and the inode to info[3], which tell a replaced file apart. */
static void file_info(const struct stat *st, net_i64s info) {
    if (info.len >= 2) {
        info.data[0] = (int64_t)st->st_size;
        info.data[1] = (int64_t)st->st_mtime;
    }
    if (info.len >= 4) {
        info.data[2] = (int64_t)st->st_mtim.tv_nsec;
        info.data[3] = (int64_t)st->st_ino;
    }
}

/* Opens path, which holds no NUL, for reading: a regular file, else -EISDIR
   for a directory and -EINVAL for anything else. O_NONBLOCK keeps a FIFO from
   blocking the open; a regular file's reads ignore it. Writes info as
   file_info does. */
int64_t net_file_open(net_bytes path, net_i64s info) {
    char p[4096];
    int64_t e0 = file_cpath(path, p);
    if (e0 < 0) return e0;
    int fd = open(p, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return -ERR(errno);
    struct stat st;
    if (fstat(fd, &st) < 0) {
        int e = errno;
        close(fd);
        return -ERR(e);
    }
    if (!S_ISREG(st.st_mode)) {
        close(fd);
        return S_ISDIR(st.st_mode) ? -ERR(EISDIR) : -ERR(EINVAL);
    }
    file_info(&st, info);
    return fd;
}

/* What net_file_open would answer for path, without opening it: 0 and info,
   or -code. AT_STATX_FORCE_SYNC has a network filesystem, such as NFS or
   CIFS, ask its server, where a stat may answer from attributes cached for up
   to a minute; a local filesystem ignores it. */
int64_t net_file_stat(net_bytes path, net_i64s info) {
    char p[4096];
    int64_t e0 = file_cpath(path, p);
    if (e0 < 0) return e0;
    struct statx sx;
    if (statx(AT_FDCWD, p, AT_STATX_FORCE_SYNC, STATX_TYPE | STATX_MODE | STATX_INO | STATX_SIZE | STATX_MTIME, &sx) < 0)
        return -ERR(errno);
    if (!S_ISREG(sx.stx_mode)) return S_ISDIR(sx.stx_mode) ? -ERR(EISDIR) : -ERR(EINVAL);
    struct stat st = {0};
    st.st_size = (off_t)sx.stx_size;
    st.st_mtim.tv_sec = (time_t)sx.stx_mtime.tv_sec;
    st.st_mtim.tv_nsec = (long)sx.stx_mtime.tv_nsec;
    st.st_ino = (ino_t)sx.stx_ino;
    file_info(&st, info);
    return 0;
}

/* The process's inotify instance, for net_file_changes and net_file_watch,
   which the threads that watch share (file_watch_users), and the last to
   stop closes: an instance for each thread would run out at
   fs.inotify.max_user_instances, 128 by default and shared by all of the
   user's processes. file_watch_gen moves on with each change read from it. */
static pthread_mutex_t file_watch_lock = PTHREAD_MUTEX_INITIALIZER;
static int file_watch_fd = -1;
static int64_t file_watch_users;
static _Atomic uint64_t file_watch_gen;
/* The errno of the first failure to set up a watch that a limit or the
   system caused, for net_file_watch_error; -1 once that reported it. */
static _Atomic int file_watch_err;

/* The calling thread's epoll instance, which holds file_watch_fd, so the
   thread learns of a change without reading the shared instance each pass:
   the kernel marks it ready in every thread's before the write or rename
   that caused the change returns. -2 before the thread's first
   net_file_changes, and -1 where the thread doesn't watch. file_watch_seen
   is the generation the thread last reported. */
static _Thread_local int file_watch_ep = -2;
static _Thread_local uint64_t file_watch_seen;

static void file_watch_failed(int e) {
    int none = 0;
    atomic_compare_exchange_strong(&file_watch_err, &none, e);
}

/* The errno of the first failure to watch that a limit or the system
   caused, such as inotify's instances or watches running out, once for the
   process, and 0 otherwise. */
int64_t net_file_watch_error(void) {
    int e = atomic_load(&file_watch_err);
    if (e <= 0 || !atomic_compare_exchange_strong(&file_watch_err, &e, -1)) return 0;
    return e;
}

static void file_watch_leave(void) {
    pthread_mutex_lock(&file_watch_lock);
    if (--file_watch_users == 0) {
        close(file_watch_fd);
        file_watch_fd = -1;
    }
    pthread_mutex_unlock(&file_watch_lock);
}

static int64_t file_watch_off(void) {
    if (file_watch_ep >= 0) {
        close(file_watch_ep);
        file_watch_leave();
    }
    file_watch_ep = -1;
    return -1;
}

/* Has the calling thread share the process's instance, opening it where no
   thread does. 1, or -1 where the thread can't watch. */
static int64_t file_watch_join(void) {
    file_watch_ep = -1;
    pthread_mutex_lock(&file_watch_lock);
    if (file_watch_fd < 0) file_watch_fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    int fd = file_watch_fd;
    if (fd >= 0) file_watch_users++;
    else file_watch_failed(errno);
    pthread_mutex_unlock(&file_watch_lock);
    if (fd < 0) return -1;
    int ep = epoll_create1(EPOLL_CLOEXEC);
    struct epoll_event ev = {.events = EPOLLIN};
    if (ep < 0 || epoll_ctl(ep, EPOLL_CTL_ADD, fd, &ev) < 0) {
        file_watch_failed(errno);
        if (ep >= 0) close(ep);
        file_watch_leave();
        return -1;
    }
    file_watch_ep = ep;
    file_watch_seen = atomic_load(&file_watch_gen);
    return 1;
}

/* Closes the calling thread's share of the instance, and has its next
   net_file_changes join again. A loop calls it as it returns: a thread
   outlives the loop, or ends without closing it. */
void net_file_unwatch(void) {
    file_watch_off();
    file_watch_ep = -2;
}

/* Whether what the process watches may have changed since this thread's last
   call: 1 where a change came, and on its first call, 0 where none did, and
   -1 where the thread doesn't watch, from then on. Which file changed doesn't
   matter, since serve_cached stats every file again. A pass where nothing
   changed costs an epoll_wait on the thread's own instance: reading the
   shared one in every pass of every worker would contend for its locks. */
int64_t net_file_changes(void) {
    if (file_watch_ep == -2) return file_watch_join();
    if (file_watch_ep < 0) return -1;
    struct epoll_event ev;
    int n = epoll_wait(file_watch_ep, &ev, 1, 0);
    if (n < 0 && errno != EINTR) return file_watch_off();
    if (n > 0) {
        /* The generation moves on before the read empties the queue: a thread
           whose epoll_wait finds it emptied then finds the move. */
        atomic_fetch_add(&file_watch_gen, 1);
        char buf[4096] __attribute__((aligned(__alignof__(struct inotify_event))));
        for (;;) {
            ssize_t got = read(file_watch_fd, buf, sizeof buf);
            if (got > 0 || (got < 0 && errno == EINTR)) continue;
            if (got < 0 && errno == EAGAIN) break;
            return file_watch_off();
        }
    }
    uint64_t gen = atomic_load_explicit(&file_watch_gen, memory_order_acquire);
    if (gen == file_watch_seen) return 0;
    file_watch_seen = gen;
    return 1;
}

/* Filesystems whose every change the kernel makes itself, so inotify reports
   it; one shared over a network, or through FUSE or 9P, changes without. */
static int file_watch_local(const char *path) {
    struct statfs s;
    if (statfs(path, &s) < 0) return 0;
    switch ((uint32_t)s.f_type) {
    case 0xEF53u:     /* ext2, ext3, ext4 */
    case 0x58465342u: /* XFS */
    case 0x9123683Eu: /* Btrfs */
    case 0x01021994u: /* tmpfs */
    case 0x794C7630u: /* overlayfs, as containers' */
    case 0xF2F52010u: /* F2FS */
    case 0x2FC12FC1u: /* ZFS */
        return 1;
    default:
        return 0;
    }
}

/* After inotify_add_watch failed: a path that can't be watched, or the
   user's watches run out (fs.inotify.max_user_watches), which is reported. */
static int64_t file_watch_unwatched(void) {
    if (errno == ENOSPC) file_watch_failed(ENOSPC);
    return file_watch_off();
}

/* Has net_file_changes report a change to the file at path, and an entry
   made, removed, renamed, or changed in its attributes in any directory on
   the way to it, from "/" or the working directory: 0 once they're watched,
   the file included or found missing. Returns -1, and the thread stops
   watching, where they can't be watched: a directory on the way missing or
   not readable, the directory or the file on a filesystem file_watch_local
   doesn't know (a file can be a mount of its own, as a container's bind mount
   of one file), past the watches the user may have, or a symbolic link,
   whose target's directories would go unwatched.
   The directories are watched from the top, so a directory renamed meanwhile
   is seen in the one above it. */
int64_t net_file_watch(net_bytes path) {
    if (file_watch_ep < 0) return -1;
    char p[4096];
    if (file_cpath(path, p) < 0) return file_watch_off();
    const uint32_t dir = IN_ATTRIB | IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO | IN_DELETE_SELF |
                         IN_MOVE_SELF | IN_ONLYDIR | IN_DONT_FOLLOW;
    const char *top = p[0] == '/' ? "/" : ".";
    char *name = strrchr(p, '/');
    if (name) {
        char c = name[1];
        name[1] = 0;
        int local = file_watch_local(p);
        name[1] = c;
        if (!local) return file_watch_off();
    } else if (!file_watch_local(top)) {
        return file_watch_off();
    }
    if (inotify_add_watch(file_watch_fd, top, dir) < 0) return file_watch_unwatched();
    for (size_t i = 1; p[i]; i++) {
        if (p[i] != '/' || p[i - 1] == '/') continue;
        p[i] = 0;
        int w = inotify_add_watch(file_watch_fd, p, dir);
        p[i] = '/';
        if (w < 0) return file_watch_unwatched();
    }
    if (inotify_add_watch(file_watch_fd, p, IN_MODIFY | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF | IN_DONT_FOLLOW) < 0)
        return errno == ENOENT ? 0 : file_watch_unwatched();
    struct stat st;
    if (lstat(p, &st) == 0 && (S_ISLNK(st.st_mode) || !file_watch_local(p))) return file_watch_off();
    return 0;
}

/* Reads buf.len bytes of fd at off into buf, fewer only at the file's end.
   Returns how many, or -code. */
int64_t net_file_read(int64_t fd, net_bytes buf, int64_t off) {
    int64_t got = 0;
    while (got < buf.len) {
        ssize_t n = pread((int)fd, buf.data + got, (size_t)(buf.len - got), (off_t)(off + got));
        if (n < 0) {
            if (errno == EINTR) continue;
            return -ERR(errno);
        }
        if (n == 0) break;
        got += n;
    }
    return got;
}

void net_file_close(int64_t fd) {
    close((int)fd);
}

/* Sends up to len bytes of file fd from off on socket s, without copying them
   through the program. Returns the bytes sent, 0 at the file's end, or -errno:
   EAGAIN when s takes no more now. */
int64_t net_sendfile(int32_t s, int64_t fd, int64_t off, int64_t len) {
    off_t o = (off_t)off;
    ssize_t n = sendfile(s, (int)fd, &o, (size_t)len);
    return n < 0 ? -ERR(errno) : n;
}

/* Sets socket s's TCP_NOTSENT_LOWAT to 16 KiB before the loop sends it a
   file, or when it switches to WebSocket: a threshold on the bytes the kernel
   holds unsent, which Linux checks on the send path too, so the rest waits in
   the file, or in the loop's charged buffer, while the client doesn't read
   (docs/decision-history.md). It stays set for the rest of the connection. A direct
   descriptor, which setsockopt can't reach, keeps the default. */
void net_file_lowat(int32_t s) {
    int v = 16384;
    if (!NET_DIRECT(s)) setsockopt(s, IPPROTO_TCP, TCP_NOTSENT_LOWAT, &v, sizeof v);
}

/* The bytes TCP socket s holds that its peer hasn't acknowledged
   (SIOCOUTQ), or -errno. A direct descriptor, which ioctl can't reach, is
   -EBADF. */
int32_t net_unacked(int32_t s) {
    int n;
    if (NET_DIRECT(s)) return -EBADF;
    return ioctl(s, SIOCOUTQ, &n) < 0 ? -errno : n;
}
