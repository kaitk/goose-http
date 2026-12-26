/* The io_uring calls of the server's io_uring loop, for ring.goose, over
   the kernel's system calls. goose build compiles this beside the program
   (http.build), so it spells out the layouts it shares with Goose, per spec
   C.2.

   Needs Linux 6.1: multishot accept (5.19), multishot receive into a provided
   buffer ring (6.0), and IORING_SETUP_DEFER_TASKRUN (6.1).

   The kernel writes a receive's bytes and reads a send's after the call that
   queued them returns, and spec §7.10 forbids C to keep a Goose argument past
   a call. So the ring owns every buffer the kernel touches: receives land in
   its provided buffers, which ur_take copies out of, ur_send copies the
   bytes it's given, ur_send_shared copies those and holds references to
   the shared blobs it sends from, and ur_send_file splices a file through
   a pipe of its own. A send of UR_INLINE bytes or more that finds nothing queued on its
   fd first goes out with send(2) inside the call, as does ur_send_pass's
   at any size, and only what the socket
   doesn't take is copied. A ring is a number to Goose, the address of its
   struct ur, and belongs to the thread that created it
   (IORING_SETUP_SINGLE_ISSUER).

   With UR_DIRECT, connections are direct descriptors: slots in a ring's
   file table, outside the process's descriptor table and its RLIMIT_NOFILE.
   A table holds RLIMIT_NOFILE slots, so a worker adds rings as tables fill,
   up to UR_RINGS; ring 0 waits, and the others wake it through an eventfd
   they share. Goose sees such a connection's fd as UR_DIRECT_FD, its ring,
   and its slot, and every call here routes by it; net_close, net_peer, and
   net_shutdown reach the ring through ur_direct (shim/net.c). Accepts are
   single-shot, UR_ACCEPTS a listener at a time, as only they give the
   peer's address, which a slot keeps for net_peer.

   Where io_uring_setup fails, as under Docker's default seccomp profile, or
   when asked, a ring is shim/ring_epoll.c's emulation over epoll instead:
   its address with the low bit set, which a struct ur's never has, and each
   call here passes it on. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE         /* F_SETPIPE_SZ */
#endif
#include <errno.h>
#include <fcntl.h>
#include <linux/io_uring.h>
#include <linux/time_types.h>
#include <poll.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <unistd.h>

_Static_assert(ENOBUFS == 105 && ECANCELED == 125, "errno values differ from src/ring.goose");

/* The layouts shared with Goose, packed as Goose packs them (spec C.2): a
   u8[:], passed by value, ring::Completion, and a slice of it. */
#pragma pack(push, 1)
typedef struct { uint8_t *data; int64_t len; } ur_bytes;
typedef struct {
    uint64_t tag;
    int32_t res, buf;
    uint8_t more, send;
} ur_completion;
typedef struct { ur_completion *data; int64_t len; } ur_completions;
#pragma pack(pop)
_Static_assert(sizeof(ur_bytes) == sizeof(void *) + 8 && sizeof(ur_completion) == 18 &&
               sizeof(ur_completions) == sizeof(void *) + 8,
               "not packed as Goose packs them");

/* io_uring over the system calls and <linux/io_uring.h>: what the ring below
   needs, and no more. A function named as one of liburing's takes the same
   arguments unless it says otherwise, and returns the same results: a count
   or 0, or -errno, so liburing's man pages describe it.

   It serves only rings set up as ur_ring_init's are, with
   IORING_SETUP_DEFER_TASKRUN and without SQPOLL, IOPOLL, or bigger entries.
   The kernel then reads the submission queue only inside the owning thread's
   io_uring_enter, but posts completions, sets flags, and takes provided
   buffers on other CPUs too. The barriers are those the comment at the top
   of the kernel's io_uring/io_uring.c asks of an application.

   Compiles against the headers of Linux 6.1, the oldest kernel the ring runs
   on; what later ones added is defined here. It isn't a header of its own,
   as goose build rebuilds a C file only when that file changes. */
#ifndef IORING_SETUP_NO_SQARRAY
#define IORING_SETUP_NO_SQARRAY (1U << 16)      /* Linux 6.6 */
#endif

struct io_uring {
    int fd;
    unsigned sq_entries, sq_mask, cq_mask;
    unsigned sq_tail;           /* the next SQE to hand out, published by a submit */
    unsigned *sq_khead, *sq_ktail, *sq_kflags;
    unsigned *cq_khead, *cq_ktail;
    struct io_uring_sqe *sqes;
    struct io_uring_cqe *cqes;
    void *sq_map, *cq_map;      /* the same mapping with IORING_FEAT_SINGLE_MMAP */
    size_t sq_len, cq_len, sqes_len;
};

static inline int io_uring_result(long r) { return r < 0 ? -errno : (int)r; }

/* Setup. */

static inline int io_uring_register(struct io_uring *r, unsigned op, const void *arg, unsigned n) {
    return io_uring_result(syscall(__NR_io_uring_register, r->fd, op, arg, n));
}

static inline void io_uring_queue_exit(struct io_uring *r) {
    if (r->sqes) munmap(r->sqes, r->sqes_len);
    if (r->cq_map && r->cq_map != r->sq_map) munmap(r->cq_map, r->cq_len);
    if (r->sq_map) munmap(r->sq_map, r->sq_len);
    close(r->fd);
}

/* Maps len bytes of ring fd's region at off into *p, which stays NULL when
   it fails. */
static inline int io_uring_map(int fd, size_t len, off_t off, void **p) {
    void *m = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_POPULATE, fd, off);
    if (m == MAP_FAILED) return -errno;
    *p = m;
    return 0;
}

/* Sets up without the submission queue's index array where the kernel can,
   and with one that maps each index to itself on those before 6.6. */
static inline int io_uring_queue_init_params(unsigned entries, struct io_uring *r, struct io_uring_params *p) {
    memset(r, 0, sizeof *r);
    p->flags |= IORING_SETUP_NO_SQARRAY;
    int fd = io_uring_result(syscall(__NR_io_uring_setup, entries, p));
    if (fd == -EINVAL) {
        p->flags &= ~IORING_SETUP_NO_SQARRAY;
        fd = io_uring_result(syscall(__NR_io_uring_setup, entries, p));
    }
    if (fd < 0) return fd;
    r->fd = fd;
    r->sq_len = p->sq_off.array + (size_t)p->sq_entries * sizeof(unsigned);
    r->cq_len = p->cq_off.cqes + (size_t)p->cq_entries * sizeof(struct io_uring_cqe);
    r->sqes_len = (size_t)p->sq_entries * sizeof(struct io_uring_sqe);
    int single = (p->features & IORING_FEAT_SINGLE_MMAP) != 0;
    if (single && r->cq_len > r->sq_len) r->sq_len = r->cq_len;
    int e = io_uring_map(fd, r->sq_len, IORING_OFF_SQ_RING, &r->sq_map);
    if (e == 0 && single) r->cq_map = r->sq_map;
    else if (e == 0) e = io_uring_map(fd, r->cq_len, IORING_OFF_CQ_RING, &r->cq_map);
    void *sqes = NULL;
    if (e == 0) e = io_uring_map(fd, r->sqes_len, IORING_OFF_SQES, &sqes);
    if (e < 0) {
        io_uring_queue_exit(r);
        return e;
    }
    char *sq = r->sq_map, *cq = r->cq_map;
    r->sqes = sqes;
    r->sq_khead = (unsigned *)(sq + p->sq_off.head);
    r->sq_ktail = (unsigned *)(sq + p->sq_off.tail);
    r->sq_kflags = (unsigned *)(sq + p->sq_off.flags);
    r->sq_mask = *(unsigned *)(sq + p->sq_off.ring_mask);
    r->sq_entries = p->sq_entries;
    r->cq_khead = (unsigned *)(cq + p->cq_off.head);
    r->cq_ktail = (unsigned *)(cq + p->cq_off.tail);
    r->cq_mask = *(unsigned *)(cq + p->cq_off.ring_mask);
    r->cqes = (struct io_uring_cqe *)(cq + p->cq_off.cqes);
    if (!(p->flags & IORING_SETUP_NO_SQARRAY)) {
        unsigned *array = (unsigned *)(sq + p->sq_off.array);
        for (unsigned i = 0; i < r->sq_entries; i++) array[i] = i;
    }
    return 0;
}

static inline int io_uring_register_files_sparse(struct io_uring *r, unsigned n) {
    struct io_uring_rsrc_register reg = { .nr = n, .flags = IORING_RSRC_REGISTER_SPARSE };
    return io_uring_register(r, IORING_REGISTER_FILES2, &reg, sizeof reg);
}

static inline int io_uring_register_eventfd(struct io_uring *r, int fd) {
    return io_uring_register(r, IORING_REGISTER_EVENTFD, &fd, 1);
}

/* Provided buffers: a ring of n entries, a power of two, for buffer group
   bgid, or NULL with the error in *err. */
static inline struct io_uring_buf_ring *io_uring_setup_buf_ring(struct io_uring *r, unsigned n, int bgid, int *err) {
    size_t len = n * sizeof(struct io_uring_buf);
    void *br = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANONYMOUS | MAP_PRIVATE, -1, 0);
    if (br == MAP_FAILED) {
        *err = -errno;
        return NULL;
    }
    struct io_uring_buf_reg reg = { .ring_addr = (uintptr_t)br, .ring_entries = n, .bgid = (uint16_t)bgid };
    *err = io_uring_register(r, IORING_REGISTER_PBUF_RING, &reg, 1);
    if (*err < 0) {
        munmap(br, len);
        return NULL;
    }
    return br;
}

static inline void io_uring_free_buf_ring(struct io_uring *r, struct io_uring_buf_ring *br, unsigned n, int bgid) {
    struct io_uring_buf_reg reg = { .bgid = (uint16_t)bgid };
    /* Still registered, the kernel may yet read it. */
    if (io_uring_register(r, IORING_UNREGISTER_PBUF_RING, &reg, 1) < 0) return;
    munmap(br, n * sizeof(struct io_uring_buf));
}

/* Writes a buffer at entries past the tail, for io_uring_buf_ring_advance to
   publish. The ring's tail lies in the first entry's resv, which this leaves
   alone. */
static inline void io_uring_buf_ring_add(struct io_uring_buf_ring *br, void *addr, unsigned len, uint16_t bid,
                                         unsigned mask, unsigned at) {
    struct io_uring_buf *b = (struct io_uring_buf *)br + ((br->tail + at) & mask);
    b->addr = (uintptr_t)addr;
    b->len = len;
    b->bid = bid;
}

static inline void io_uring_buf_ring_advance(struct io_uring_buf_ring *br, unsigned n) {
    __atomic_store_n(&br->tail, (uint16_t)(br->tail + n), __ATOMIC_RELEASE);
}

/* Submission. */

/* A cleared SQE, or NULL when the queue is full. The head's load is acquire,
   so that the entry is written only once the kernel is done with it. */
static inline struct io_uring_sqe *io_uring_get_sqe(struct io_uring *r) {
    if (r->sq_tail - __atomic_load_n(r->sq_khead, __ATOMIC_ACQUIRE) >= r->sq_entries) return NULL;
    struct io_uring_sqe *sqe = &r->sqes[r->sq_tail++ & r->sq_mask];
    memset(sqe, 0, sizeof *sqe);
    return sqe;
}

static inline int io_uring_enter(struct io_uring *r, unsigned submit, unsigned wait, unsigned flags,
                                 const void *arg, size_t len) {
    return io_uring_result(syscall(__NR_io_uring_enter, r->fd, submit, wait, flags, arg, len));
}

/* Publishes the SQEs handed out, and returns how many the kernel hasn't
   taken, those a short submit left among them. */
static inline unsigned io_uring_flush(struct io_uring *r) {
    __atomic_store_n(r->sq_ktail, r->sq_tail, __ATOMIC_RELEASE);
    return r->sq_tail - __atomic_load_n(r->sq_khead, __ATOMIC_RELAXED);
}

static inline unsigned io_uring_sq_flags(const struct io_uring *r) {
    return __atomic_load_n(r->sq_kflags, __ATOMIC_RELAXED);
}

/* Runs the kernel's deferred work, which with DEFER_TASKRUN is what posts
   completions: only an enter with GETEVENTS does. */
static inline int io_uring_get_events(struct io_uring *r) {
    return io_uring_enter(r, 0, 0, IORING_ENTER_GETEVENTS, NULL, 0);
}

/* Enters with nothing to submit too, when the kernel has work deferred or
   completions that overflowed the queue. */
static inline int io_uring_submit(struct io_uring *r) {
    unsigned n = io_uring_flush(r);
    int get = (io_uring_sq_flags(r) & (IORING_SQ_CQ_OVERFLOW | IORING_SQ_TASKRUN)) != 0;
    if (!n && !get) return 0;
    return io_uring_enter(r, n, 0, get ? IORING_ENTER_GETEVENTS : 0, NULL, 0);
}

static inline int io_uring_submit_and_wait(struct io_uring *r, unsigned wait) {
    return io_uring_enter(r, io_uring_flush(r), wait, IORING_ENTER_GETEVENTS, NULL, 0);
}

static inline int io_uring_submit_and_get_events(struct io_uring *r) { return io_uring_submit_and_wait(r, 0); }

/* Completion. */

static inline unsigned io_uring_cq_ready(const struct io_uring *r) {
    return __atomic_load_n(r->cq_ktail, __ATOMIC_ACQUIRE) - *r->cq_khead;
}

/* Gives the oldest n completions' entries back to the kernel, once they're
   read. */
static inline void io_uring_cq_advance(struct io_uring *r, unsigned n) {
    if (n) __atomic_store_n(r->cq_khead, *r->cq_khead + n, __ATOMIC_RELEASE);
}

/* Submits, and waits for wait completions or until ts. With that many ready
   it only submits, and with nothing to submit either, it doesn't enter.
   Unlike liburing's it returns no completion, and 0 where that returns
   -ETIME for a wait that the kernel ended early with neither. */
static inline int io_uring_submit_and_wait_timeout(struct io_uring *r, unsigned wait, struct __kernel_timespec *ts) {
    unsigned n = io_uring_flush(r);
    if (io_uring_cq_ready(r) >= wait) return n ? io_uring_enter(r, n, 0, 0, NULL, 0) : 0;
    struct io_uring_getevents_arg arg = { .ts = (uintptr_t)ts };
    return io_uring_enter(r, n, wait, IORING_ENTER_GETEVENTS | IORING_ENTER_EXT_ARG, &arg, sizeof arg);
}

/* Requests, each into an SQE from io_uring_get_sqe, which is clear: these
   write only what isn't 0. */

static inline void io_uring_prep(struct io_uring_sqe *sqe, int op, int fd, const void *addr, unsigned len) {
    sqe->opcode = (uint8_t)op;
    sqe->fd = fd;
    sqe->addr = (uintptr_t)addr;
    sqe->len = len;
}

static inline void io_uring_sqe_set_data64(struct io_uring_sqe *sqe, uint64_t data) { sqe->user_data = data; }

static inline void io_uring_prep_nop(struct io_uring_sqe *sqe) { io_uring_prep(sqe, IORING_OP_NOP, -1, NULL, 0); }

static inline void io_uring_prep_send(struct io_uring_sqe *sqe, int fd, const void *data, size_t len, int flags) {
    io_uring_prep(sqe, IORING_OP_SEND, fd, data, (unsigned)len);
    sqe->msg_flags = (unsigned)flags;
}

static inline void io_uring_prep_sendmsg(struct io_uring_sqe *sqe, int fd, const struct msghdr *m, unsigned flags) {
    io_uring_prep(sqe, IORING_OP_SENDMSG, fd, m, 1);
    sqe->msg_flags = flags;
}

/* Into buffer group bgid's buffers, where liburing's takes a buffer and
   leaves the group to its caller. */
static inline void io_uring_prep_recv_multishot(struct io_uring_sqe *sqe, int fd, int bgid) {
    io_uring_prep(sqe, IORING_OP_RECV, fd, NULL, 0);
    sqe->ioprio = IORING_RECV_MULTISHOT;
    sqe->flags = IOSQE_BUFFER_SELECT;
    sqe->buf_group = (uint16_t)bgid;
}

/* liburing's without an address, which many accepts would overwrite. */
static inline void io_uring_prep_multishot_accept(struct io_uring_sqe *sqe, int fd, int flags) {
    io_uring_prep(sqe, IORING_OP_ACCEPT, fd, NULL, 0);
    sqe->accept_flags = (unsigned)flags;
    sqe->ioprio = IORING_ACCEPT_MULTISHOT;
}

/* Into a free slot of the file table, which the completion's res names, as
   liburing's does given IORING_FILE_INDEX_ALLOC. */
static inline void io_uring_prep_accept_direct(struct io_uring_sqe *sqe, int fd, struct sockaddr *addr,
                                               socklen_t *len, int flags) {
    io_uring_prep(sqe, IORING_OP_ACCEPT, fd, addr, 0);
    sqe->addr2 = (uintptr_t)len;
    sqe->accept_flags = (unsigned)flags;
    sqe->file_index = IORING_FILE_INDEX_ALLOC;
}

static inline void io_uring_prep_close(struct io_uring_sqe *sqe, int fd) {
    io_uring_prep(sqe, IORING_OP_CLOSE, fd, NULL, 0);
}

static inline void io_uring_prep_close_direct(struct io_uring_sqe *sqe, unsigned slot) {
    io_uring_prep_close(sqe, 0);
    sqe->file_index = slot + 1;         /* 0 is no slot */
}

static inline void io_uring_prep_shutdown(struct io_uring_sqe *sqe, int fd, int how) {
    io_uring_prep(sqe, IORING_OP_SHUTDOWN, fd, NULL, (unsigned)how);
}

static inline void io_uring_prep_cancel64(struct io_uring_sqe *sqe, uint64_t data) {
    io_uring_prep(sqe, IORING_OP_ASYNC_CANCEL, -1, NULL, 0);
    sqe->addr = data;
}

static inline void io_uring_prep_poll_add(struct io_uring_sqe *sqe, int fd, unsigned events) {
    io_uring_prep(sqe, IORING_OP_POLL_ADD, fd, NULL, 0);
#if __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    events = events << 16 | events >> 16;
#endif
    sqe->poll32_events = events;
}

static inline void io_uring_prep_poll_multishot(struct io_uring_sqe *sqe, int fd, unsigned events) {
    io_uring_prep_poll_add(sqe, fd, events);
    sqe->len = IORING_POLL_ADD_MULTI;
}

/* An offset is -1 for a pipe. */
static inline void io_uring_prep_splice(struct io_uring_sqe *sqe, int in, int64_t in_off, int out, int64_t out_off,
                                        unsigned len, unsigned flags) {
    io_uring_prep(sqe, IORING_OP_SPLICE, out, NULL, len);
    sqe->off = (uint64_t)out_off;
    sqe->splice_off_in = (uint64_t)in_off;
    sqe->splice_fd_in = in;
    sqe->splice_flags = flags;
}

/* A request's user_data: a Goose tag shifted left 2 (UR_TAGGED), a send
   record's address (UR_SEND), UR_QUIET for cancels and closes, whose
   completions nobody needs, or an armed socket's index shifted left 2
   (UR_ARMED). Tags fit in 62 bits. */
#define UR_TAGGED 0
#define UR_SEND 1
#define UR_QUIET 2
#define UR_ARMED 3
/* Under UR_ARMED, past any armed socket's index: a direct accept, with its
   listener and record below, ring 0's poll of the extra rings' eventfd, and
   a direct shutdown, with its ring and slot below. */
#define UR_ACCEPTED ((uint64_t)1 << 56)
#define UR_XRINGS ((uint64_t)1 << 57)
#define UR_SHUT ((uint64_t)1 << 58)

/* A direct connection's fd, as Goose sees it. */
#define UR_DIRECT_FD (1 << 30)
#define UR_SLOT_BITS 20
#define UR_FD_DIRECT(fd) (((fd) & UR_DIRECT_FD) != 0)
#define UR_FD_RING(fd) (((fd) >> UR_SLOT_BITS) & 0x3ff)
#define UR_FD_SLOT(fd) ((fd) & ((1 << UR_SLOT_BITS) - 1))
#define UR_RINGS 16
#define UR_ACCEPTS 32

/* A socket net_arm armed on the ring (ur_arm): a one-shot poll for the key of
   the exchange that waits for it. A key takes 64 bits, so it stays here, and
   the poll's completion reaches Goose as the ring's socket tag with the
   record's index in buf, for ur_socket to turn into the key. A record
   disarmed before its completion is read is stale: its completion is
   dropped, and ur_socket gives 0. A record polling or reported is on its
   key's chain (ur_arm_chain), which ur_disarm walks. */
enum { UR_ARM_FREE, UR_ARM_POLLING, UR_ARM_REPORTED, UR_ARM_STALE };
struct ur_arm {
    uint64_t key;
    int32_t state;
    int32_t next;           /* the next on its chain, or free, or -1 */
    int32_t fd;             /* for fdarms and ur_unarm */
};

/* A key's slot, http.goose's later_slot: its exchange's, the same for every
   key ring_disarm's mask takes together. */
#define UR_KEY_SLOT(key) ((key) >> 44)

/* A send's bytes, owned by the ring until the send's last completion.
   Records of up to UR_SMALL bytes come in UR_CLASSES powers of two from
   UR_MIN, each with its own free list, so that a ring's records of small
   responses, one for each send in flight, pack into few pages. Bigger ones,
   sized in UR_BIG steps, go back to another while it holds under UR_KEEP
   bytes: freed to malloc, a record that size goes back to the kernel, and
   the next one faults its pages in again. */
#define UR_MIN 256
#define UR_CLASSES 6
#define UR_SMALL (UR_MIN << (UR_CLASSES - 1))
#define UR_BIG 65536
#define UR_KEEP (4u << 20)
/* Below this, a syscall per send costs more than the copy it saves: sent
   inline at every size, tier B's responses of 0.3-13 KB lost 6-10% of their
   rate, and at 64 KB nothing (task 021); HttpArena's async lost 17% (task
   075). */
#define UR_INLINE 65536
struct ur_send {
    struct ur_send *next;   /* behind it on its fd, or on a free list */
    uint64_t tag;
    int32_t fd;
    uint32_t gen;           /* fd's generation when the send was queued */
    uint32_t len, off;
    uint32_t pre;           /* bytes ur_send sent itself, before data */
    uint32_t cap;           /* data's size */
    /* A file's send (ur_send_file) has no data: it splices the file into
       its pipe, and the pipe into the socket, one step at a time. After a
       short socket splice, it waits for writability before it sends the
       bytes left in the pipe. */
    int32_t file;           /* -1 for a send of data */
    int32_t err;            /* why it failed before it started, or 0 */
    struct ur_pipe *pipe;
    int64_t foff, fleft;    /* what's left of the file to put in the pipe */
    uint32_t piped;         /* bytes in the pipe, still to send */
    uint8_t polling;        /* waiting for POLLOUT with bytes left in the pipe */
    /* A gathered send (ur_send_shared) has its bytes in claim, and data
       holds its sendmsg's header and vector (ur_gather_of). */
    struct shared_claim *claim;
    unsigned char data[];
};

/* A gathered send's sendmsg: up to UR_IOV of its claim's runs at a time,
   in its record's data, which stays put until the send's last completion. */
#define UR_IOV 64
struct ur_gather {
    struct msghdr m;
    struct iovec v[UR_IOV];
};
static struct ur_gather *ur_gather_of(struct ur_send *s) {
    return (struct ur_gather *)(((uintptr_t)s->data + 15) & ~(uintptr_t)15);
}
#define UR_GATHER_CAP (sizeof(struct ur_gather) + 15)

/* A pipe, which a file's send holds while it lasts. Empty ones are kept for
   the next file. */
struct ur_pipe {
    struct ur_pipe *next;
    int32_t rd, wr;
    uint32_t cap;
};
#define UR_PIPES 64
#define UR_PIPE_SIZE (1 << 20)

/* Per connection slot, the low 32 bits of its tag (ring.goose's
   ring_close), its sends in order, the first in flight, and the number of
   times this ring closed the slot's connection. Indexing by slot rather
   than fd keeps each worker's table as small as the connections it holds.
   One send at a time keeps a connection's bytes in order. A send's rest,
   or the next send, goes out only while its slot's generation is the
   send's: once the ring closes the connection, the next one may take the
   slot. */
struct ur_fd {
    struct ur_send *head, *last;
    uint32_t gen;
};

/* A direct slot's peer, as net_peer gives it: the address IPv6 or
   IPv4-mapped, and the port, or -EAFNOSUPPORT.

   Its shutdowns in flight hold its close back (shut, closing): the kernel
   always runs a shutdown from io-wq, which finds a fixed file by its slot
   only then, so a close and an accept before it would give it the next
   connection in that slot. */
struct ur_peer {
    uint8_t addr[16];
    int32_t port;
    uint16_t shut;
    uint16_t closing;
};

/* A ring and its provided buffers, which its receives' completions number
   from its index times nbufs. */
struct ur_ring {
    struct io_uring ring;
    struct io_uring_buf_ring *br;
    unsigned char *bufs;
    int given;              /* buffers given back since the last ur_wait */
    int recvs;              /* receives queued since the last ur_wait */
    uint32_t open;          /* direct: slots in use, or an accept's to fill */
    struct ur_peer *peers;  /* direct: each slot's */
};

/* A direct accept in flight, into its sockaddr; ring -1 when free. */
struct ur_acc {
    int32_t ring;
    socklen_t len;
    struct sockaddr_storage ss;
};

/* A listener that direct accepts serve, while wanted, from ur_accept to its
   cancel or an error. */
struct ur_listen {
    int32_t fd;
    uint64_t tag;
    int wanted;
    int32_t inflight;
    struct ur_acc acc[UR_ACCEPTS];
};

struct ur {
    struct ur_ring rs[UR_RINGS];
    int32_t nrs;
    uint32_t reaps;         /* ur_wait's calls, which pick the ring it reaps first */
    uint32_t nbufs, buflen;
    /* Direct descriptors: each table's slots, the ring accepts go to, the
       listeners, the one a freed slot goes to first, and the eventfd the
       extra rings signal, or -1. */
    int direct;
    uint32_t slots;
    int32_t acc;
    struct ur_listen **ls;
    int32_t nls;
    int32_t refill;
    int32_t xfd;
    struct ur_send *free[UR_CLASSES];
    struct ur_send *big;
    uint32_t kept;          /* the bytes of big's records */
    struct ur_fd *fds;
    uint32_t nfds;
    struct ur_pipe *pipes;  /* empty, to reuse */
    uint32_t npipes;
    /* Sends ur_send finished itself, for the next ur_wait to report. */
    ur_completion *sent;
    int32_t nsent, capsent;
    /* The waker (ur_waker), its eventfd, and its completions' tag. */
    int64_t waker;
    int32_t wfd;
    uint64_t wtag;
    /* The armed sockets' records, those in use below narms, how many are
       polling or reported, and their completions' tag (ur_bind). chains
       has caparms heads, a record's by its key's slot. fdarms counts, for
       each fd below nfdarms, its records polling or reported, so ur_unarm
       scans only for an fd that has one. */
    struct ur_arm *arms;
    int32_t *chains, *fdarms;
    int32_t narms, caparms, freearm, live;
    uint32_t nfdarms;
    uint64_t stag;
};

/* The ring net_arm arms sockets on: the calling thread's, once ur_bind binds
   it. */
static _Thread_local struct ur *ur_bound;

/* The calling thread's ring with direct descriptors, for net_close,
   net_peer, and net_shutdown on one. */
static _Thread_local struct ur *ur_direct;

/* From shim/net.c. */
int64_t net_waker(int32_t ep, uint64_t tag);
int32_t net_waker_fd(int64_t w);
void net_waker_clear(int64_t w);
void net_loop_ring(int32_t (*arm)(int32_t fd, uint32_t events, uint64_t tag), void (*disarm)(uint64_t tag),
                   void (*unarm)(int32_t fd));
void net_direct_ring(int32_t (*close_fd)(int32_t), int32_t (*peer)(int32_t, uint8_t *),
                     int32_t (*shut)(int32_t, int32_t));
void net_forget_peer(int32_t fd);
static int32_t ur_direct_close(int32_t fd);
static int32_t ur_direct_peer(int32_t fd, uint8_t *out);
static int32_t ur_direct_shutdown(int32_t fd, int32_t how);

/* shim/ring_epoll.c, built with its functions named urp_*. */
int64_t urp_create(int32_t entries, int32_t nbufs, int32_t buflen, int32_t flags);
void urp_accept(int64_t h, int32_t fd, uint64_t tag);
void urp_recv(int64_t h, int32_t fd, uint64_t tag);
uint8_t urp_recv_spare(int64_t h, int32_t fd, uint64_t tag);
int32_t urp_send(int64_t h, int32_t fd, uint64_t tag, ur_bytes data);
int32_t urp_send_pass(int64_t h, int32_t fd, uint64_t tag, ur_bytes data, uint8_t more);
int32_t urp_send_file(int64_t h, int32_t fd, uint64_t tag, int64_t file, int64_t off, int64_t len);
int32_t urp_send_shared(int64_t h, int32_t fd, uint64_t tag, ur_bytes data);
void urp_cancel(int64_t h, uint64_t tag);
void urp_close(int64_t h, int32_t fd, uint64_t tag, uint8_t reading);
void urp_take(int64_t h, int32_t buf, int64_t off, ur_bytes dst);
void urp_give(int64_t h, int32_t buf);
int32_t urp_wait(int64_t h, ur_completions out, int32_t timeout_us, int32_t batch_us);
void urp_destroy(int64_t h);
int64_t urp_waker(int64_t h, uint64_t tag);
int32_t urp_listeners(void);
void urp_bind(int64_t h, uint64_t tag);
uint64_t urp_socket(int64_t h, int32_t k);
void urp_disarm(int64_t h, uint64_t key, uint64_t mask);

/* From shim/shared.c: a gathered send's claim on its bytes. */
struct shared_claim *shared_claim_take(const uint8_t *data, int64_t len);
int64_t shared_claim_len(const struct shared_claim *c);
int32_t shared_claim_iov(const struct shared_claim *c, int64_t off, struct iovec *v, int32_t max);
void shared_claim_free(struct shared_claim *c);

/* ur_create's flags, ring.goose's RING_EMULATE, RING_REQUIRE, and
   RING_DIRECT. */
#define UR_EMULATE 1
#define UR_REQUIRE 2
#define UR_DIRECT 4

/* Whether h is an emulated ring, and the emulation's own handle for it. */
#define UR_EMULATED(h) (((h) & 1) != 0)
#define UR_POLL(h) ((h) & ~(int64_t)1)

static int64_t ur_emulate(int32_t entries, int32_t nbufs, int32_t buflen) {
    int64_t h = urp_create(entries, nbufs, buflen, 0);
    return h < 0 ? h : h | 1;
}

/* Whether ur_create gets an io_uring ring here: 0, or the error that makes it
   fall back to the emulation. Sets up and tears down a small ring as
   ur_create sets up its own. */
int32_t ur_probe(void) {
    struct io_uring ring;
    struct io_uring_params p;
    memset(&p, 0, sizeof p);
    p.flags = IORING_SETUP_SINGLE_ISSUER | IORING_SETUP_DEFER_TASKRUN | IORING_SETUP_SUBMIT_ALL;
    int r = io_uring_queue_init_params(2, &ring, &p);
    if (r < 0) return r;
    struct io_uring_buf_ring *br = io_uring_setup_buf_ring(&ring, 1, 0, &r);
    if (br) io_uring_free_buf_ring(&ring, br, 1, 0);
    io_uring_queue_exit(&ring);
    return br ? 0 : r;
}

/* An io_uring ring takes any number of listeners, and the emulation it may
   fall back to takes this many. */
int32_t ur_listeners(void) { return urp_listeners(); }

/* An SQE on ring r, submitting what's queued first if its submission queue
   is full. */
static struct io_uring_sqe *ur_sqe_on(struct ur_ring *r) {
    struct io_uring_sqe *sqe = io_uring_get_sqe(&r->ring);
    if (!sqe) {
        io_uring_submit(&r->ring);
        sqe = io_uring_get_sqe(&r->ring);
    }
    return sqe;
}

static struct io_uring_sqe *ur_sqe(struct ur *u) { return ur_sqe_on(&u->rs[0]); }

/* The ring a connection's requests go to. */
static struct ur_ring *ur_ring_of(struct ur *u, int32_t fd) {
    return &u->rs[UR_FD_DIRECT(fd) ? UR_FD_RING(fd) : 0];
}

/* Points sqe, prepared with fd, at a direct fd's slot as a fixed file. */
static void ur_target(struct io_uring_sqe *sqe, int32_t fd) {
    if (!UR_FD_DIRECT(fd)) return;
    sqe->fd = UR_FD_SLOT(fd);
    sqe->flags |= IOSQE_FIXED_FILE;
}

/* Sets up ring r, with entries submission entries and four times as many
   completions, nbufs provided buffers of buflen bytes in buffer group 0, and
   with direct descriptors, slots of them. nbufs must be a power of two.
   Returns 0 or the error, with nothing left to free. */
static int ur_ring_init(struct ur_ring *r, int32_t entries, uint32_t nbufs, uint32_t buflen, uint32_t slots) {
    struct io_uring_params p;
    memset(&p, 0, sizeof p);
    p.flags = IORING_SETUP_SINGLE_ISSUER | IORING_SETUP_DEFER_TASKRUN |
              IORING_SETUP_TASKRUN_FLAG | IORING_SETUP_SUBMIT_ALL | IORING_SETUP_CQSIZE;
    p.cq_entries = (unsigned)entries * 4;
    int e = io_uring_queue_init_params((unsigned)entries, &r->ring, &p);
    if (e < 0) return e;
    if (slots) {
        e = io_uring_register_files_sparse(&r->ring, slots);
        r->peers = e < 0 ? NULL : calloc(slots, sizeof *r->peers);
        if (e >= 0 && !r->peers) e = -ENOMEM;
        if (e < 0) {
            io_uring_queue_exit(&r->ring);
            return e;
        }
    }
    r->bufs = aligned_alloc(4096, (size_t)nbufs * (size_t)buflen);
    if (!r->bufs) e = -ENOMEM;
    else r->br = io_uring_setup_buf_ring(&r->ring, nbufs, 0, &e);
    if (!r->br) {
        io_uring_queue_exit(&r->ring);
        free(r->bufs);
        free(r->peers);
        return e;
    }
    for (uint32_t i = 0; i < nbufs; i++)
        io_uring_buf_ring_add(r->br, r->bufs + (size_t)i * buflen, buflen, (uint16_t)i, nbufs - 1, i);
    io_uring_buf_ring_advance(r->br, nbufs);
    return 0;
}

/* A ring of entries submission entries and four times as many completions,
   with nbufs provided buffers of buflen bytes in buffer group 0. nbufs must
   be a power of two. With UR_DIRECT, its connections are direct descriptors,
   in tables of RLIMIT_NOFILE slots. */
int64_t ur_create(int32_t entries, int32_t nbufs, int32_t buflen, int32_t flags) {
    if (flags & UR_EMULATE) return ur_emulate(entries, nbufs, buflen);
    struct ur *u = calloc(1, sizeof *u);
    if (!u) return -ENOMEM;
    u->nbufs = (uint32_t)nbufs;
    u->buflen = (uint32_t)buflen;
    u->xfd = -1;
    if (flags & UR_DIRECT) {
        struct rlimit l;
        rlim_t n = getrlimit(RLIMIT_NOFILE, &l) == 0 ? l.rlim_cur : 1024;
        u->direct = 1;
        u->slots = n < ((rlim_t)1 << UR_SLOT_BITS) ? (uint32_t)n : (1u << UR_SLOT_BITS) - 1;
    }
    int r = ur_ring_init(&u->rs[0], entries, u->nbufs, u->buflen, u->slots);
    if (r < 0) {
        free(u);
        return r == -ENOMEM || (flags & UR_REQUIRE) ? r : ur_emulate(entries, nbufs, buflen);
    }
    u->nrs = 1;
    if (u->direct) {
        ur_direct = u;
        net_direct_ring(ur_direct_close, ur_direct_peer, ur_direct_shutdown);
    }
    return (int64_t)(intptr_t)u;
}

/* Ring 0's poll of the extra rings' eventfd, which each wakes when work
   comes to it while it has none queued. */
static void ur_poll_xrings(struct ur *u) {
    struct io_uring_sqe *sqe = ur_sqe(u);
    io_uring_prep_poll_multishot(sqe, u->xfd, POLLIN);
    io_uring_sqe_set_data64(sqe, UR_XRINGS << 2 | UR_ARMED);
}

/* Another ring, as ring 0 is set up, or -1. */
static int32_t ur_add_ring(struct ur *u) {
    if (u->nrs == UR_RINGS) return -1;
    if (u->xfd < 0) {
        u->xfd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
        if (u->xfd < 0) return -1;
        ur_poll_xrings(u);
    }
    struct ur_ring *r = &u->rs[u->nrs];
    memset(r, 0, sizeof *r);
    if (ur_ring_init(r, (int32_t)u->rs[0].ring.sq_entries, u->nbufs, u->buflen, u->slots) < 0) return -1;
    if (io_uring_register_eventfd(&r->ring, u->xfd) < 0) {
        io_uring_free_buf_ring(&r->ring, r->br, u->nbufs, 0);
        io_uring_queue_exit(&r->ring);
        free(r->bufs);
        free(r->peers);
        return -1;
    }
    return u->nrs++;
}

/* The ring to accept into, with a slot free for one more accept: the one
   accepts go to while it has room, else the first with a quarter of its
   slots free, else a new one, else any with a slot free. -1 when no ring can
   take one. */
static int32_t ur_accepting(struct ur *u) {
    if (u->rs[u->acc].open < u->slots) return u->acc;
    int32_t any = -1;
    for (int32_t i = 0; i < u->nrs; i++) {
        if (u->rs[i].open <= u->slots - u->slots / 4) return u->acc = i;
        if (any < 0 && u->rs[i].open < u->slots) any = i;
    }
    int32_t i = ur_add_ring(u);
    if (i < 0) i = any;
    return i < 0 ? -1 : (u->acc = i);
}

/* Queues listener l's direct accepts, up to UR_ACCEPTS in flight. */
static void ur_fill(struct ur *u, int32_t li) {
    struct ur_listen *l = u->ls[li];
    for (int32_t k = 0; l->wanted && k < UR_ACCEPTS; k++) {
        struct ur_acc *a = &l->acc[k];
        if (a->ring >= 0) continue;
        int32_t ri = ur_accepting(u);
        if (ri < 0) return;
        struct ur_ring *r = &u->rs[ri];
        a->ring = ri;
        a->len = sizeof a->ss;
        r->open++;
        l->inflight++;
        struct io_uring_sqe *sqe = ur_sqe_on(r);
        /* No SOCK_CLOEXEC: a direct descriptor has nothing to close at exec,
           and the kernel refuses the flag for one. */
        io_uring_prep_accept_direct(sqe, l->fd, (struct sockaddr *)&a->ss, &a->len, SOCK_NONBLOCK);
        io_uring_sqe_set_data64(sqe, (UR_ACCEPTED | (uint64_t)li << 8 | (uint64_t)k) << 2 | UR_ARMED);
    }
}

/* Queues a multishot accept on the listener fd, or with direct descriptors
   single-shot ones, which go on until a cancel of tag or an error. Accepted
   sockets don't block: io_uring runs a splice on a worker thread of its own,
   which a splice into a blocking socket holds until the client reads. */
void ur_accept(int64_t h, int32_t fd, uint64_t tag) {
    if (UR_EMULATED(h)) {
        urp_accept(UR_POLL(h), fd, tag);
        return;
    }
    struct ur *u = (struct ur *)(intptr_t)h;
    if (u->direct) {
        int32_t li = 0;
        while (li < u->nls && u->ls[li]->fd != fd) li++;
        if (li == u->nls) {
            struct ur_listen **g = realloc(u->ls, (size_t)(u->nls + 1) * sizeof *g);
            struct ur_listen *l = g ? malloc(sizeof *l) : NULL;
            if (g) u->ls = g;
            if (!l) return;
            l->fd = fd;
            l->inflight = 0;
            for (int k = 0; k < UR_ACCEPTS; k++) l->acc[k].ring = -1;
            u->ls[u->nls++] = l;
        }
        u->ls[li]->tag = tag;
        u->ls[li]->wanted = 1;
        ur_fill(u, li);
        return;
    }
    struct io_uring_sqe *sqe = ur_sqe(u);
    io_uring_prep_multishot_accept(sqe, fd, SOCK_CLOEXEC | SOCK_NONBLOCK);
    io_uring_sqe_set_data64(sqe, tag << 2 | UR_TAGGED);
}

/* Queues a multishot receive into the provided buffers. */
void ur_recv(int64_t h, int32_t fd, uint64_t tag) {
    if (UR_EMULATED(h)) {
        urp_recv(UR_POLL(h), fd, tag);
        return;
    }
    struct ur *u = (struct ur *)(intptr_t)h;
    struct ur_ring *r = ur_ring_of(u, fd);
    r->recvs++;
    struct io_uring_sqe *sqe = ur_sqe_on(r);
    io_uring_prep_recv_multishot(sqe, fd, 0);
    ur_target(sqe, fd);
    io_uring_sqe_set_data64(sqe, tag << 2 | UR_TAGGED);
}

/* ur_recv, if fd's ring will have a provided buffer free for this receive at
   the next ur_wait, beside one for each receive queued since the last;
   returns whether it queued it. Free then are at least the buffers given back
   since the last ur_wait, and at least all but one for each completion not
   yet reaped: the loop gives each buffer back in the pass that reaps it, and
   with IORING_SETUP_DEFER_TASKRUN the kernel fills none between waits. The
   kernel issues the receives queued before others' armed ones take buffers,
   so this one gets its buffer and keeps its place. */
uint8_t ur_recv_spare(int64_t h, int32_t fd, uint64_t tag) {
    if (UR_EMULATED(h)) return urp_recv_spare(UR_POLL(h), fd, tag);
    struct ur *u = (struct ur *)(intptr_t)h;
    struct ur_ring *r = ur_ring_of(u, fd);
    int rest = (int)u->nbufs - (int)io_uring_cq_ready(&r->ring);
    if (r->recvs >= (r->given > rest ? r->given : rest)) return 0;
    ur_recv(h, fd, tag);
    return 1;
}

/* Queues s's next step: for data, a send of the rest; for a file, a splice
   of the file into the pipe while it's empty, else of the pipe into the
   socket, a poll of the socket for writability after a short splice, or a
   no-op to report err. */
static void ur_prep_send(struct ur *u, struct ur_send *s) {
    struct io_uring_sqe *sqe = ur_sqe_on(ur_ring_of(u, s->fd));
    if (s->claim) {
        struct ur_gather *g = ur_gather_of(s);
        g->m = (struct msghdr){ .msg_iov = g->v, .msg_iovlen = (size_t)shared_claim_iov(s->claim, s->off, g->v, UR_IOV) };
        io_uring_prep_sendmsg(sqe, s->fd, &g->m, MSG_NOSIGNAL);
        ur_target(sqe, s->fd);
    } else if (s->file < 0) {
        io_uring_prep_send(sqe, s->fd, s->data + s->off, s->len - s->off, MSG_NOSIGNAL);
        ur_target(sqe, s->fd);
    } else if (s->err) {
        io_uring_prep_nop(sqe);
    } else if (s->polling) {
        io_uring_prep_poll_add(sqe, s->fd, POLLOUT);
        ur_target(sqe, s->fd);
    } else if (s->piped > 0) {
        /* A splice's fd is its output, so a fixed file is the socket's; the
           pipe, its input, stays a plain descriptor. */
        io_uring_prep_splice(sqe, s->pipe->rd, -1, s->fd, -1, s->piped, 0);
        ur_target(sqe, s->fd);
    } else {
        uint32_t n = s->fleft < s->pipe->cap ? (uint32_t)s->fleft : s->pipe->cap;
        io_uring_prep_splice(sqe, s->file, s->foff, s->pipe->wr, -1, n, 0);
    }
    io_uring_sqe_set_data64(sqe, (uint64_t)(uintptr_t)s | UR_SEND);
}

/* Connection slot x's record, or NULL when out of memory. */
static struct ur_fd *ur_fd_of(struct ur *u, uint32_t x) {
    if (x >= u->nfds) {
        uint32_t n = u->nfds ? u->nfds : 1024;
        while (n <= x) n *= 2;
        struct ur_fd *g = realloc(u->fds, n * sizeof *g);
        if (!g) return NULL;
        memset(g + u->nfds, 0, (n - u->nfds) * sizeof *g);
        u->fds = g;
        u->nfds = n;
    }
    return &u->fds[x];
}

/* Appends s to f's sends, and queues it if it's first. */
static void ur_enqueue(struct ur *u, struct ur_fd *f, struct ur_send *s) {
    s->gen = f->gen;
    s->next = NULL;
    if (f->last) {
        f->last->next = s;
        f->last = s;
        return;
    }
    f->head = f->last = s;
    ur_prep_send(u, s);
}

/* Copies data and queues a send of it, with MSG_NOSIGNAL, behind the sends
   on fd before it. One that waits takes data into its own record when it
   has room, and then reports both: one copy, one send. A short send is
   queued again for the rest inside ur_wait, which reports 0 bytes with more
   set for it, and every byte with the last, as the record holds them until
   then. One the socket refuses reports its error, uncopied.
   Returns 1 where the socket took every byte at once: its completion then
   reports 0 bytes, as the caller has nothing of it waiting. */
static int32_t ur_send_at(struct ur *u, int32_t fd, uint64_t tag, ur_bytes data, int64_t at_once, int flags);

/* Room in u->sent, the completions ur_wait reports before the rings', for
   one more: 0, or -ENOMEM. */
static int32_t ur_sent_room(struct ur *u) {
    if (u->nsent < u->capsent) return 0;
    int32_t cap = u->capsent ? u->capsent * 2 : 64;
    ur_completion *g = realloc(u->sent, (size_t)cap * sizeof *g);
    if (!g) return -ENOMEM;
    u->sent = g;
    u->capsent = cap;
    return 0;
}

int32_t ur_send(int64_t h, int32_t fd, uint64_t tag, ur_bytes data) {
    if (UR_EMULATED(h)) return urp_send(UR_POLL(h), fd, tag, data);
    return ur_send_at((struct ur *)(intptr_t)h, fd, tag, data, UR_INLINE, 0);
}

/* ur_send, for a pass of a burst the caller sends in several: one that
   finds nothing queued on fd goes out inside the call at any size, with
   MSG_MORE where more, so that its short last segment waits for the next
   pass. With no data, it pushes what the last pass's MSG_MORE held back. */
int32_t ur_send_pass(int64_t h, int32_t fd, uint64_t tag, ur_bytes data, uint8_t more) {
    if (UR_EMULATED(h)) return urp_send_pass(UR_POLL(h), fd, tag, data, more);
    if (!data.len) {
        int one = 1;
        if (!UR_FD_DIRECT(fd)) setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
        return 1;
    }
    return ur_send_at((struct ur *)(intptr_t)h, fd, tag, data, 1, more ? MSG_MORE : 0);
}

/* ur_send's: a send of at_once bytes or more that finds nothing queued on fd
   goes out first with send(2) and flags. */
static int32_t ur_send_at(struct ur *u, int32_t fd, uint64_t tag, ur_bytes data, int64_t at_once, int flags) {
    struct ur_send *s;
    struct ur_fd *f = ur_fd_of(u, (uint32_t)tag);
    if (!f) return -ENOMEM;
    s = f->last;
    if (s && s != f->head && s->file < 0 && !s->claim && s->cap - s->len >= data.len) {
        memcpy(s->data + s->len, data.data, (size_t)data.len);
        s->len += (uint32_t)data.len;
        return 0;
    }
    s = NULL;
    uint32_t pre = 0;
    /* send(2) needs a descriptor in the process's table, which a direct
       one isn't. */
    if (!f->head && data.len >= at_once && !UR_FD_DIRECT(fd)) {
        /* The completion's slot comes first: once every byte has gone out,
           the send can't fail. */
        if (ur_sent_room(u) < 0) return -ENOMEM;
        ssize_t w = send(fd, data.data, (size_t)data.len, MSG_NOSIGNAL | MSG_DONTWAIT | flags);
        if (w == data.len) {
            u->sent[u->nsent++] = (ur_completion){ .tag = tag, .res = 0, .buf = -1, .more = 0, .send = 1 };
            return 1;
        }
        /* The client left: its error is the send's completion, as io_uring's
           would be, without a copy of bytes no socket will take. */
        if (w < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
            u->sent[u->nsent++] = (ur_completion){ .tag = tag, .res = -errno, .buf = -1, .more = 0, .send = 1 };
            return 0;
        }
        if (w > 0) {
            pre = (uint32_t)w;
            data.data += w;
            data.len -= w;
        }
    }
    int k = 0;
    if (data.len <= UR_SMALL) {
        while ((UR_MIN << k) < data.len) k++;
        if (u->free[k]) {
            s = u->free[k];
            u->free[k] = s->next;
        }
    } else {
        for (struct ur_send **p = &u->big; *p; p = &(*p)->next) {
            if ((*p)->cap >= data.len) {
                s = *p;
                *p = s->next;
                u->kept -= s->cap;
                break;
            }
        }
    }
    if (!s) {
        size_t cap = data.len <= UR_SMALL ? (size_t)UR_MIN << k : ((size_t)data.len + UR_BIG - 1) / UR_BIG * UR_BIG;
        s = malloc(sizeof *s + cap);
        if (!s) return -ENOMEM;
        s->cap = (uint32_t)cap;
    }
    s->tag = tag;
    s->fd = fd;
    s->len = (uint32_t)data.len;
    s->off = 0;
    s->pre = pre;
    s->file = -1;
    s->claim = NULL;
    memcpy(s->data, data.data, (size_t)data.len);
    ur_enqueue(u, f, s);
    return 0;
}

/* Queues a send of data and the ranges shared_defer deferred into it, with
   one sendmsg a step, behind the sends on fd before it, and takes the
   ranges' references (shim/shared.c), which the record holds until its last
   completion. Only data is copied. A short send is queued again for the
   rest inside ur_wait, as ur_send's is. */
int32_t ur_send_shared(int64_t h, int32_t fd, uint64_t tag, ur_bytes data) {
    if (UR_EMULATED(h)) return urp_send_shared(UR_POLL(h), fd, tag, data);
    struct ur *u = (struct ur *)(intptr_t)h;
    struct shared_claim *c = shared_claim_take(data.data, data.len);
    if (!c) return -ENOMEM;
    struct ur_fd *f = ur_fd_of(u, (uint32_t)tag);
    int k = 0;
    while ((UR_MIN << k) < (int64_t)UR_GATHER_CAP) k++;
    struct ur_send *s = NULL;
    if (f && u->free[k]) {
        s = u->free[k];
        u->free[k] = s->next;
    } else if (f) {
        s = malloc(sizeof *s + ((size_t)UR_MIN << k));
        if (s) s->cap = (uint32_t)UR_MIN << k;
    }
    if (!s) {
        shared_claim_free(c);
        return -ENOMEM;
    }
    s->tag = tag;
    s->fd = fd;
    s->len = (uint32_t)shared_claim_len(c);
    s->off = s->pre = 0;
    s->file = -1;
    s->claim = c;
    ur_enqueue(u, f, s);
    return 0;
}

/* An empty pipe, as big as the system lets it grow up to UR_PIPE_SIZE, or
   NULL with errno set. */
static struct ur_pipe *ur_pipe_get(struct ur *u) {
    struct ur_pipe *p = u->pipes;
    if (p) {
        u->pipes = p->next;
        u->npipes--;
        return p;
    }
    p = malloc(sizeof *p);
    if (!p) return NULL;
    int fds[2];
    if (pipe2(fds, O_CLOEXEC) < 0) {
        int e = errno;
        free(p);
        errno = e;
        return NULL;
    }
    p->rd = fds[0];
    p->wr = fds[1];
    fcntl(p->wr, F_SETPIPE_SZ, UR_PIPE_SIZE);
    int cap = fcntl(p->wr, F_GETPIPE_SZ);
    p->cap = cap > 0 ? (uint32_t)cap : 65536;
    return p;
}

/* Ends a file's send: closes the file, and keeps its pipe if it's empty. */
static void ur_file_end(struct ur *u, struct ur_send *s) {
    close(s->file);
    s->file = -1;
    struct ur_pipe *p = s->pipe;
    s->pipe = NULL;
    if (!p) return;
    if (s->piped == 0 && u->npipes < UR_PIPES) {
        p->next = u->pipes;
        u->pipes = p;
        u->npipes++;
        return;
    }
    close(p->rd);
    close(p->wr);
    free(p);
}

/* Queues a send of len bytes of file from off behind the sends on fd before
   it, spliced through a pipe, so the bytes never reach the program. The ring
   owns file from here on, also when this fails. Without a pipe, the send
   still goes in the queue, to fail in its turn. */
int32_t ur_send_file(int64_t h, int32_t fd, uint64_t tag, int64_t file, int64_t off, int64_t len) {
    if (UR_EMULATED(h)) return urp_send_file(UR_POLL(h), fd, tag, file, off, len);
    struct ur *u = (struct ur *)(intptr_t)h;
    struct ur_fd *f = ur_fd_of(u, (uint32_t)tag);
    struct ur_send *s = NULL;
    if (f && u->free[0]) {
        s = u->free[0];
        u->free[0] = s->next;
    } else if (f) {
        s = malloc(sizeof *s + UR_MIN);
        if (s) s->cap = UR_MIN;
    }
    if (!s) {
        close((int)file);
        return -ENOMEM;
    }
    s->tag = tag;
    s->fd = fd;
    s->len = s->off = s->pre = 0;
    s->claim = NULL;
    s->file = (int32_t)file;
    s->foff = off;
    s->fleft = len;
    s->piped = 0;
    s->polling = 0;
    s->pipe = ur_pipe_get(u);
    s->err = s->pipe ? 0 : -errno;
    ur_enqueue(u, f, s);
    return 0;
}

static void ur_send_free(struct ur *u, struct ur_send *s);

/* A step of file send s completed with res. Queues the next, or ends the
   send. Returns whether it wrote a completion into c: one for each piece
   that went out, and one for an error. */
static int ur_file_step(struct ur *u, struct ur_send *s, int32_t res, ur_completion *c) {
    struct ur_fd *f = &u->fds[(uint32_t)s->tag];
    int live = s->gen == f->gen;
    int32_t err = live ? s->err : -ECANCELED;
    int more = 0;
    if (!err && s->polling) {
        /* res is the poll's revents mask. POLLERR and POLLHUP retry the
           splice too, so that the splice reports the socket's error. */
        s->polling = 0;
        if (res > 0) {
            ur_prep_send(u, s);
            return 0;
        }
        err = res < 0 ? res : -EIO;
    } else if (!err && s->piped == 0) {
        if (res > 0) {
            s->piped = (uint32_t)res;
            s->foff += res;
            s->fleft -= res;
            ur_prep_send(u, s);
            return 0;
        }
        err = res < 0 ? res : -EIO;     /* the file ended early */
    } else if (!err) {
        if (res == -EAGAIN) {
            s->polling = 1;
            ur_prep_send(u, s);
            return 0;
        }
        if (res <= 0) {
            err = res < 0 ? res : -EPIPE;
        } else {
            s->piped -= (uint32_t)res;
            more = s->piped > 0 || s->fleft > 0;
            s->polling = s->piped > 0;
            if (more) ur_prep_send(u, s);
        }
    }
    c->tag = s->tag;
    c->res = err ? err : res;
    c->buf = -2;
    c->more = (uint8_t)more;
    c->send = 1;
    if (more) return 1;
    ur_file_end(u, s);
    if (live) {
        f->head = s->next;
        if (f->head) ur_prep_send(u, f->head);
        else f->last = NULL;
    }
    ur_send_free(u, s);
    return 1;
}

static void ur_send_free(struct ur *u, struct ur_send *s) {
    if (s->claim) {
        shared_claim_free(s->claim);
        s->claim = NULL;
    }
    if (s->cap <= UR_SMALL) {
        int k = 0;
        while ((UR_MIN << k) < s->cap) k++;
        s->next = u->free[k];
        u->free[k] = s;
    } else if (u->kept + s->cap <= UR_KEEP) {
        s->next = u->big;
        u->big = s;
        u->kept += s->cap;
    } else {
        free(s);
    }
}

/* Queues a cancel on r of the request with user_data ud. */
static void ur_cancel_on(struct ur_ring *r, uint64_t ud) {
    struct io_uring_sqe *sqe = ur_sqe_on(r);
    io_uring_prep_cancel64(sqe, ud);
    io_uring_sqe_set_data64(sqe, UR_QUIET);
    sqe->flags |= IOSQE_CQE_SKIP_SUCCESS;
}

/* Queues a cancel of the request queued with tag: with direct descriptors,
   a listener's accepts, or on each ring, as the tag doesn't say which. */
void ur_cancel(int64_t h, uint64_t tag) {
    if (UR_EMULATED(h)) {
        urp_cancel(UR_POLL(h), tag);
        return;
    }
    struct ur *u = (struct ur *)(intptr_t)h;
    for (int32_t li = 0; li < u->nls; li++) {
        struct ur_listen *l = u->ls[li];
        if (l->tag != tag || !l->wanted) continue;
        /* With none in flight, which a full table leaves, no completion
           would end the accept: this one does, through ur_wait. Without
           room for it the accept goes on, and the loop holds what it
           takes. */
        if (l->inflight == 0) {
            if (ur_sent_room(u) < 0) return;
            u->sent[u->nsent++] = (ur_completion){ .tag = tag, .res = -ECANCELED, .buf = -1, .more = 0, .send = 0 };
        }
        l->wanted = 0;
        for (int32_t k = 0; k < UR_ACCEPTS; k++) {
            if (l->acc[k].ring >= 0)
                ur_cancel_on(&u->rs[l->acc[k].ring], (UR_ACCEPTED | (uint64_t)li << 8 | (uint64_t)k) << 2 | UR_ARMED);
        }
        return;
    }
    for (int32_t i = 0; i < u->nrs; i++) ur_cancel_on(&u->rs[i], tag << 2 | UR_TAGGED);
}

/* Queues a cancel of the receive queued on fd with tag, while reading, and
   of the send in flight in tag's connection slot, then fd's close. A queued
   request holds a reference to the socket, so closing fd alone would leave
   the connection open until the request ended. The sends waiting behind the
   one in flight are dropped, with no completion. */
static void ur_close_now(struct ur *u, struct ur_ring *r, int32_t fd);
void ur_close(int64_t h, int32_t fd, uint64_t tag, uint8_t reading) {
    if (UR_EMULATED(h)) {
        urp_close(UR_POLL(h), fd, tag, reading);
        return;
    }
    struct ur *u = (struct ur *)(intptr_t)h;
    struct ur_ring *r = ur_ring_of(u, fd);
    /* By user_data, which the kernel finds by hash, and only what's there: a
       cancel by fd walks every bucket of the ring's poll table. */
    if (reading) ur_cancel_on(r, tag << 2 | UR_TAGGED);
    uint32_t x = (uint32_t)tag;
    if (x < u->nfds) {
        struct ur_fd *f = &u->fds[x];
        if (f->head) {
            for (struct ur_send *s = f->head->next, *next; s; s = next) {
                next = s->next;
                if (s->file >= 0) ur_file_end(u, s);
                ur_send_free(u, s);
            }
            f->head->next = NULL;
            /* A splice may be filling its pipe: not empty, so not reused. */
            if (f->head->file >= 0) f->head->piped = 1;
            ur_cancel_on(r, (uint64_t)(uintptr_t)f->head | UR_SEND);
        }
        f->head = f->last = NULL;
        f->gen++;
    }
    ur_close_now(u, r, fd);
}

/* Queues fd's close on its ring r, or, while a direct fd's shutdowns are in
   flight, leaves it to the last one's completion. A direct close frees a
   slot, which a listener whose accepts stopped at a full table takes: only
   an accept's completion queues another, and such a listener has none in
   flight. */
static void ur_close_now(struct ur *u, struct ur_ring *r, int32_t fd) {
    if (UR_FD_DIRECT(fd) && r->peers[UR_FD_SLOT(fd)].shut) {
        r->peers[UR_FD_SLOT(fd)].closing = 1;
        return;
    }
    struct io_uring_sqe *sqe = ur_sqe_on(r);
    if (UR_FD_DIRECT(fd)) {
        io_uring_prep_close_direct(sqe, (unsigned)UR_FD_SLOT(fd));
        r->open--;
    } else {
        net_forget_peer(fd);
        io_uring_prep_close(sqe, fd);
    }
    io_uring_sqe_set_data64(sqe, UR_QUIET);
    sqe->flags |= IOSQE_CQE_SKIP_SUCCESS;
    if (!UR_FD_DIRECT(fd) || u->nls == 0) return;
    /* Starting at the next listener each time, so that one whose clients
       take each slot as it frees doesn't keep it from the others. */
    u->refill = (u->refill + 1) % u->nls;
    for (int32_t k = 0; k < u->nls; k++) {
        int32_t li = (u->refill + k) % u->nls;
        if (u->ls[li]->wanted && u->ls[li]->inflight == 0) ur_fill(u, li);
    }
}

/* A direct shutdown's completion, for ring x / slots's slot x % slots: the
   close it held back goes out once it was the last. */
static void ur_shut_done(struct ur *u, uint32_t x) {
    uint32_t ri = x / u->slots;
    struct ur_peer *p = &u->rs[ri].peers[x % u->slots];
    if (--p->shut > 0 || !p->closing) return;
    p->closing = 0;
    ur_close_now(u, &u->rs[ri], UR_DIRECT_FD | (int32_t)(ri << UR_SLOT_BITS) | (int32_t)(x % u->slots));
}

/* net_close, net_peer, and net_shutdown on a direct fd of the calling
   thread's ring (shim/net.c's net_direct_ring). net_close has no tag to
   find the connection's sends by: they end with the ring. */
static int32_t ur_direct_close(int32_t fd) {
    ur_close_now(ur_direct, ur_ring_of(ur_direct, fd), fd);
    return 0;
}

static int32_t ur_direct_peer(int32_t fd, uint8_t *out) {
    struct ur_peer *p = &ur_direct->rs[UR_FD_RING(fd)].peers[UR_FD_SLOT(fd)];
    memcpy(out, p->addr, 16);
    return p->port;
}

static int32_t ur_direct_shutdown(int32_t fd, int32_t how) {
    struct ur_ring *r = ur_ring_of(ur_direct, fd);
    r->peers[UR_FD_SLOT(fd)].shut++;
    struct io_uring_sqe *sqe = ur_sqe_on(r);
    io_uring_prep_shutdown(sqe, fd, how);
    ur_target(sqe, fd);
    uint64_t x = (uint64_t)UR_FD_RING(fd) * ur_direct->slots + (uint64_t)UR_FD_SLOT(fd);
    io_uring_sqe_set_data64(sqe, (UR_SHUT | x) << 2 | UR_ARMED);
    return 0;
}

/* Keeps accept a's peer for its slot. */
static void ur_keep_peer(struct ur_ring *r, uint32_t slot, struct ur_acc *a) {
    struct ur_peer *p = &r->peers[slot];
    p->port = -EAFNOSUPPORT;
    if (a->ss.ss_family == AF_INET) {
        struct sockaddr_in *s = (struct sockaddr_in *)&a->ss;
        memset(p->addr, 0, 10);
        p->addr[10] = p->addr[11] = 0xff;
        memcpy(p->addr + 12, &s->sin_addr, 4);
        p->port = ntohs(s->sin_port);
    } else if (a->ss.ss_family == AF_INET6) {
        struct sockaddr_in6 *s = (struct sockaddr_in6 *)&a->ss;
        memcpy(p->addr, &s->sin6_addr, 16);
        p->port = ntohs(s->sin6_port);
    }
}

static void ur_poll_waker(struct ur *u) {
    struct io_uring_sqe *sqe = ur_sqe(u);
    io_uring_prep_poll_multishot(sqe, u->wfd, POLLIN);
    io_uring_sqe_set_data64(sqe, u->wtag << 2 | UR_TAGGED);
}

/* A waker (shim/mail.c) on the ring: an eventfd of its own, which a
   multishot poll watches, so each wake ends the ring's wait with a
   completion of tag, res 0, and no buffer. ur_wait empties the eventfd. The
   waker is closed after the ring is destroyed, which ends the poll. */
int64_t ur_waker(int64_t h, uint64_t tag) {
    if (UR_EMULATED(h)) return urp_waker(UR_POLL(h), tag);
    struct ur *u = (struct ur *)(intptr_t)h;
    int64_t w = net_waker(-1, 0);
    if (w < 0) return w;
    u->waker = w;
    u->wfd = net_waker_fd(w);
    u->wtag = tag;
    ur_poll_waker(u);
    return w;
}

static int32_t *ur_arm_chain(struct ur *u, uint64_t key) {
    return &u->chains[UR_KEY_SLOT(key) & (uint64_t)(u->caparms - 1)];
}

static void ur_arm_link(struct ur *u, int32_t k) {
    int32_t *p = ur_arm_chain(u, u->arms[k].key);
    u->arms[k].next = *p;
    *p = k;
}

static void ur_arm_unlink(struct ur *u, int32_t k) {
    int32_t *p = ur_arm_chain(u, u->arms[k].key);
    while (*p != k) p = &u->arms[*p].next;
    *p = u->arms[k].next;
}

/* Doubles the records, and the chains with them, which keeps a chain to
   about one record in the expected case (docs/architecture.md). */
static int32_t ur_arms_grow(struct ur *u) {
    if (u->caparms > INT32_MAX / 2) return -ENOMEM;
    int32_t cap = u->caparms ? u->caparms * 2 : 16;
    int32_t *c = malloc((size_t)cap * sizeof *c);
    if (!c) return -ENOMEM;
    struct ur_arm *g = realloc(u->arms, (size_t)cap * sizeof *g);
    if (!g) {
        free(c);
        return -ENOMEM;
    }
    free(u->chains);
    u->arms = g;
    u->chains = c;
    u->caparms = cap;
    memset(c, 0xff, (size_t)cap * sizeof *c);
    for (int32_t k = 0; k < u->narms; k++)
        if (g[k].state == UR_ARM_POLLING || g[k].state == UR_ARM_REPORTED) ur_arm_link(u, k);
    return 0;
}

/* Queues a one-shot poll of fd for events, POLLIN or POLLOUT, which are
   EPOLLIN and EPOLLOUT, on the bound ring, for key: net_arm's, while
   ur_bind binds it. */
static int32_t ur_arm(int32_t fd, uint32_t events, uint64_t key) {
    struct ur *u = ur_bound;
    if (fd < 0) return -EBADF;
    if ((uint32_t)fd >= u->nfdarms) {
        uint32_t n = u->nfdarms ? u->nfdarms : 64;
        while (n <= (uint32_t)fd) n *= 2;
        int32_t *g = realloc(u->fdarms, n * sizeof *g);
        if (!g) return -ENOMEM;
        memset(g + u->nfdarms, 0, (n - u->nfdarms) * sizeof *g);
        u->fdarms = g;
        u->nfdarms = n;
    }
    int32_t k;
    if (u->freearm) {
        k = u->freearm - 1;
        u->freearm = u->arms[k].next + 1;
    } else {
        if (u->narms == u->caparms && ur_arms_grow(u) < 0) return -ENOMEM;
        k = u->narms++;
    }
    u->arms[k] = (struct ur_arm){ .key = key, .state = UR_ARM_POLLING, .fd = fd };
    ur_arm_link(u, k);
    u->live++;
    u->fdarms[fd]++;
    struct io_uring_sqe *sqe = ur_sqe(u);
    io_uring_prep_poll_add(sqe, fd, (events & (POLLIN | POLLOUT)) | POLLRDHUP);
    io_uring_sqe_set_data64(sqe, (uint64_t)k << 2 | UR_ARMED);
    return 0;
}

static void ur_disarm_bound(uint64_t key);
static void ur_unarm(int32_t fd);

/* Makes net_arm, net_disarm, and net_unarm, on the calling thread, arm
   sockets on ring h, with completions of tag, until h is destroyed. */
void ur_bind(int64_t h, uint64_t tag) {
    if (UR_EMULATED(h)) {
        urp_bind(UR_POLL(h), tag);
        return;
    }
    struct ur *u = (struct ur *)(intptr_t)h;
    u->stag = tag;
    ur_bound = u;
    net_loop_ring(ur_arm, ur_disarm_bound, ur_unarm);
}

static void ur_arm_free(struct ur *u, int32_t k) {
    u->arms[k].state = UR_ARM_FREE;
    u->arms[k].next = u->freearm - 1;
    u->freearm = k + 1;
}

/* Makes record k, taken off its chain, stale, and cancels its poll if it's
   still in the kernel, which holds the socket open until then. */
static void ur_arm_stale(struct ur *u, int32_t k) {
    struct ur_arm *a = &u->arms[k];
    if (a->state == UR_ARM_POLLING) {
        struct io_uring_sqe *sqe = ur_sqe(u);
        io_uring_prep_cancel64(sqe, (uint64_t)k << 2 | UR_ARMED);
        io_uring_sqe_set_data64(sqe, UR_QUIET);
        sqe->flags |= IOSQE_CQE_SKIP_SUCCESS;
    }
    a->state = UR_ARM_STALE;
    u->live--;
    u->fdarms[a->fd]--;
}

/* Makes stale every socket armed for a key whose bits under mask are key's
   (ur_arm_stale). mask keeps the slot's bits (UR_KEY_SLOT), so only key's
   chain holds them. */
void ur_disarm(int64_t h, uint64_t key, uint64_t mask) {
    if (UR_EMULATED(h)) {
        urp_disarm(UR_POLL(h), key, mask);
        return;
    }
    struct ur *u = (struct ur *)(intptr_t)h;
    if (!u->live) return;
    for (int32_t *p = ur_arm_chain(u, key); *p >= 0;) {
        int32_t k = *p;
        struct ur_arm *a = &u->arms[k];
        if ((a->key ^ key) & mask) {
            p = &a->next;
            continue;
        }
        *p = a->next;
        ur_arm_stale(u, k);
    }
}

/* net_disarm's: the sockets armed for key on the bound ring. */
static void ur_disarm_bound(uint64_t key) {
    ur_disarm((int64_t)(intptr_t)ur_bound, key, ~(uint64_t)0);
}

/* net_unarm's: makes stale every record of fd, polling or reported, on the
   bound ring, before fd closes. A poll not yet submitted would otherwise
   watch whatever socket takes the fd next, or complete with -EBADF, and one
   in the kernel would hold the socket open; either would wake its key.
   Usually fd's wait has ended, and its count is 0; otherwise a scan of the
   records finds its few. */
static void ur_unarm(int32_t fd) {
    struct ur *u = ur_bound;
    if ((uint32_t)fd >= u->nfdarms) return;
    for (int32_t k = 0; k < u->narms && u->fdarms[fd] > 0; k++) {
        struct ur_arm *a = &u->arms[k];
        if (a->fd != fd || (a->state != UR_ARM_POLLING && a->state != UR_ARM_REPORTED)) continue;
        ur_arm_unlink(u, k);
        ur_arm_stale(u, k);
    }
}

/* The key of the armed socket whose completion had buf k, or 0 when it was
   disarmed since. Frees the record. */
uint64_t ur_socket(int64_t h, int32_t k) {
    if (UR_EMULATED(h)) return urp_socket(UR_POLL(h), k);
    struct ur *u = (struct ur *)(intptr_t)h;
    uint64_t key = 0;
    if (u->arms[k].state == UR_ARM_REPORTED) {
        key = u->arms[k].key;
        ur_arm_unlink(u, k);
        u->live--;
        u->fdarms[u->arms[k].fd]--;
    }
    ur_arm_free(u, k);
    return key;
}

/* Copies dst.len bytes of provided buffer buf from off into dst. */
void ur_take(int64_t h, int32_t buf, int64_t off, ur_bytes dst) {
    if (UR_EMULATED(h)) {
        urp_take(UR_POLL(h), buf, off, dst);
        return;
    }
    struct ur *u = (struct ur *)(intptr_t)h;
    struct ur_ring *r = &u->rs[(uint32_t)buf / u->nbufs];
    memcpy(dst.data, r->bufs + (size_t)((uint32_t)buf % u->nbufs) * u->buflen + off, (size_t)dst.len);
}

/* Gives provided buffer buf back to the kernel, at the next ur_wait. */
void ur_give(int64_t h, int32_t buf) {
    if (UR_EMULATED(h)) {
        urp_give(UR_POLL(h), buf);
        return;
    }
    struct ur *u = (struct ur *)(intptr_t)h;
    struct ur_ring *r = &u->rs[(uint32_t)buf / u->nbufs];
    uint32_t b = (uint32_t)buf % u->nbufs;
    io_uring_buf_ring_add(r->br, r->bufs + (size_t)b * u->buflen, u->buflen,
                          (uint16_t)b, u->nbufs - 1, r->given++);
}

/* A direct accept's completion on ring ri, for accept record k of listener
   li: a new connection, reported as listener's tag with its fd, or an
   error. The listener's accepts go on until a cancel or an error, so only
   the last completion after either reports more as 0. Returns whether it
   wrote a completion into c. */
static int ur_accepted(struct ur *u, int32_t li, int32_t k, int32_t res, ur_completion *c) {
    struct ur_listen *l = u->ls[li];
    struct ur_acc *a = &l->acc[k];
    struct ur_ring *r = &u->rs[a->ring];
    int32_t ri = a->ring;
    a->ring = -1;
    l->inflight--;
    if (res < 0) r->open--;
    /* A client that gave up before its accept. */
    if (res == -ECONNABORTED) res = -EAGAIN;
    if (res >= 0) ur_keep_peer(r, (uint32_t)res, a);
    else if (res != -ECANCELED && res != -EAGAIN) l->wanted = 0;
    ur_fill(u, li);
    /* One that gave up, as the last after a cancel, ends the accept as
       ECANCELED: unreported, the loop would never queue it again. */
    if (res == -EAGAIN && !l->wanted && l->inflight == 0) res = -ECANCELED;
    if (res == -EAGAIN || (res == -ECANCELED && (l->wanted || l->inflight > 0))) return 0;
    *c = (ur_completion){ .tag = l->tag, .buf = -1, .send = 0,
                          .res = res >= 0 ? UR_DIRECT_FD | ri << UR_SLOT_BITS | res : res,
                          .more = (uint8_t)(l->wanted || l->inflight > 0) };
    return 1;
}

/* Writes ring ri's completions into out from n, up to out.len, and returns
   the new count. */
static int32_t ur_reap(struct ur *u, int32_t ri, ur_completions out, int32_t n) {
    struct ur_ring *r = &u->rs[ri];
    const struct io_uring_cqe *cqes = r->ring.cqes;
    unsigned head = *r->ring.cq_khead, mask = r->ring.cq_mask;
    unsigned ready = io_uring_cq_ready(&r->ring), seen = 0;
    while (seen < ready && n < out.len) {
        const struct io_uring_cqe *cqe = &cqes[(head + seen++) & mask];
        uint64_t ud = cqe->user_data;
        ur_completion *c = &out.data[n];
        /* UR_QUIET and UR_ARMED in one test, which receives and sends don't
           pass. */
        if (ud & 2) {
            if ((ud & 3) == UR_QUIET) continue;
            uint64_t v = ud >> 2;
            if (v & UR_XRINGS) {
                uint64_t x;
                if (read(u->xfd, &x, sizeof x) < 0) { /* already empty */ }
                if (!(cqe->flags & IORING_CQE_F_MORE)) ur_poll_xrings(u);
                continue;
            }
            if (v & UR_ACCEPTED) {
                n += ur_accepted(u, (int32_t)(v >> 8 & 0xffff), (int32_t)(v & 0xff), cqe->res, c);
                continue;
            }
            if (v & UR_SHUT) {
                ur_shut_done(u, (uint32_t)v);
                continue;
            }
            int32_t k = (int32_t)v;
            if (u->arms[k].state == UR_ARM_STALE) {
                ur_arm_free(u, k);
                continue;
            }
            u->arms[k].state = UR_ARM_REPORTED;
            *c = (ur_completion){ .tag = u->stag, .res = cqe->res, .buf = k, .more = 0, .send = 0 };
            n++;
            continue;
        }
        if ((ud & 3) == UR_SEND) {
            struct ur_send *s = (struct ur_send *)(uintptr_t)(ud & ~(uint64_t)3);
            if (s->file >= 0) {
                n += ur_file_step(u, s, cqe->res, c);
                continue;
            }
            struct ur_fd *f = &u->fds[(uint32_t)s->tag];
            int live = s->gen == f->gen;
            int rest = cqe->res > 0 && s->off + (uint32_t)cqe->res < s->len;
            if (rest && live) {
                s->off += (uint32_t)cqe->res;
                ur_prep_send(u, s);
                *c = (ur_completion){ .tag = s->tag, .res = 0, .buf = -1, .more = 1, .send = 1 };
                n++;
                continue;
            }
            c->tag = s->tag;
            c->res = rest ? -ECANCELED : cqe->res < 0 ? cqe->res : (int32_t)(s->len + s->pre);
            c->buf = -1;
            c->more = 0;
            c->send = 1;
            if (live) {
                f->head = s->next;
                if (f->head) ur_prep_send(u, f->head);
                else f->last = NULL;
            }
            ur_send_free(u, s);
        } else if (u->waker && ud >> 2 == u->wtag) {
            /* The poll ends on an error or an overflow of the completion
               queue; it's queued again, and the wake reported either way. */
            net_waker_clear(u->waker);
            if (!(cqe->flags & IORING_CQE_F_MORE)) ur_poll_waker(u);
            c->tag = u->wtag;
            c->res = 0;
            c->buf = -1;
            c->more = 1;
            c->send = 0;
        } else {
            c->tag = ud >> 2;
            c->res = cqe->res;
            c->buf = cqe->flags & IORING_CQE_F_BUFFER
                         ? (int32_t)((uint32_t)ri * u->nbufs + (cqe->flags >> IORING_CQE_BUFFER_SHIFT)) : -1;
            c->more = (cqe->flags & IORING_CQE_F_MORE) != 0;
            c->send = 0;
        }
        n++;
    }
    io_uring_cq_advance(&r->ring, seen);
    return n;
}

/* Submits what's queued, waits up to timeout_us (-1: no limit) for at least
   one completion, and writes up to out.len of them into out. Leaves any
   others for the next call. With batch_us above 0, a wait that may block
   first waits for out.len completions, up to batch_us and never past
   timeout_us, and only with none by then for the first as before: one wake
   for many completions under load, two enters when idle. Linux 6.12's
   min_wait does it in one, but the kernels this serves include 6.8.
   Extra rings submit first and collect without waiting: one with
   completions already keeps ring 0 from blocking, and one that gets work
   while ring 0 blocks wakes it through their eventfd. */
int32_t ur_wait(int64_t h, ur_completions out, int32_t timeout_us, int32_t batch_us) {
    if (UR_EMULATED(h)) return urp_wait(UR_POLL(h), out, timeout_us, batch_us);
    struct ur *u = (struct ur *)(intptr_t)h;
    int busy = u->nsent > 0;
    for (int32_t i = 0; i < u->nrs; i++) {
        struct ur_ring *x = &u->rs[i];
        if (x->given) {
            io_uring_buf_ring_advance(x->br, x->given);
            x->given = 0;
        }
        x->recvs = 0;
        if (i == 0) continue;
        int e = io_uring_submit_and_get_events(&x->ring);
        if (e < 0 && e != -EINTR && e != -EBUSY && e != -EAGAIN) return e;
        if (io_uring_cq_ready(&x->ring) > 0) busy = 1;
    }
    struct io_uring *ring = &u->rs[0].ring;
    int r;
    long long left_us = timeout_us;
    if (!busy && batch_us > 0 && left_us != 0) {
        long long us = left_us > 0 && left_us < batch_us ? left_us : batch_us;
        struct __kernel_timespec ts = { us / 1000000, (us % 1000000) * 1000 };
        r = io_uring_submit_and_wait_timeout(ring, (unsigned)out.len, &ts);
        if (r < 0 && r != -ETIME) return r;
        if (io_uring_cq_ready(ring) > 0) goto take;
        if (left_us > 0) {
            left_us -= us;
            if (left_us == 0) goto take;
        }
    }
    if (busy) {
        r = io_uring_submit_and_get_events(ring);
    } else if (left_us < 0) {
        r = io_uring_submit_and_wait(ring, 1);
    } else {
        struct __kernel_timespec ts = { left_us / 1000000, (left_us % 1000000) * 1000 };
        r = io_uring_submit_and_wait_timeout(ring, 1, &ts);
    }
    if (r < 0 && r != -ETIME) return r;
take:;
    int32_t n = u->nsent < out.len ? u->nsent : (int32_t)out.len;
    /* u->sent stays NULL until a completion needs it, and the C library's
       memcpy may not take NULL even for no bytes. */
    if (n > 0) {
        memcpy(out.data, u->sent, (size_t)n * sizeof *u->sent);
        u->nsent -= n;
        memmove(u->sent, u->sent + n, (size_t)u->nsent * sizeof *u->sent);
    }
    /* Each call starts at the next ring, so that one whose completions fill
       out doesn't keep the others' waiting. */
    int32_t first = (int32_t)(u->reaps++ % (uint32_t)u->nrs);
    for (int32_t k = 0; k < u->nrs; k++) {
        int32_t i = (first + k) % u->nrs;
        struct io_uring *ri = &u->rs[i].ring;
        if (i > 0 && !busy) io_uring_get_events(ri);
        /* An enter runs at most 20 of the kernel's deferred items (Linux
           6.10's IO_LOCAL_TW_DEFAULT_MAX); the rest wait for the next. The
           loop stops at nbufs completions so they're reaped before the
           ring's receives use up its provided buffers. */
        for (unsigned had = 0, now = io_uring_cq_ready(ri);
             now - had >= 20 && now < u->nbufs && now < out.len - (uint32_t)n &&
             (io_uring_sq_flags(ri) & IORING_SQ_TASKRUN);
             now = io_uring_cq_ready(ri)) {
            had = now;
            if (io_uring_get_events(ri) < 0) break;
        }
        n = ur_reap(u, i, out, n);
    }
    return n;
}

/* Tears the ring down, with whatever is still queued on it. The records of
   sends in flight aren't freed: only a completion says when the kernel is
   done with one, so a gathered one keeps its blobs' references too. Those
   waiting behind them are freed, and release theirs. Their files and pipes are
   closed, as the kernel holds its own reference to one in use, except those
   of a file's send in flight when ur_close dropped its fd. */
void ur_destroy(int64_t h) {
    if (UR_EMULATED(h)) {
        urp_destroy(UR_POLL(h));
        return;
    }
    struct ur *u = (struct ur *)(intptr_t)h;
    for (int32_t i = 0; i < u->nrs; i++) {
        io_uring_free_buf_ring(&u->rs[i].ring, u->rs[i].br, u->nbufs, 0);
        io_uring_queue_exit(&u->rs[i].ring);
        free(u->rs[i].bufs);
        free(u->rs[i].peers);
    }
    if (u->xfd >= 0) close(u->xfd);
    for (int32_t i = 0; i < u->nls; i++) free(u->ls[i]);
    free(u->ls);
    if (ur_direct == u) {
        ur_direct = NULL;
        net_direct_ring(NULL, NULL, NULL);
    }
    for (uint32_t fd = 0; fd < u->nfds; fd++) {
        if (!u->fds[fd].head) continue;
        if (u->fds[fd].head->file >= 0) {
            u->fds[fd].head->piped = 1;     /* not empty: close the pipe */
            ur_file_end(u, u->fds[fd].head);
        }
        for (struct ur_send *s = u->fds[fd].head->next, *next; s; s = next) {
            next = s->next;
            if (s->file >= 0) ur_file_end(u, s);
            if (s->claim) shared_claim_free(s->claim);
            free(s);
        }
    }
    while (u->pipes) {
        struct ur_pipe *p = u->pipes;
        u->pipes = p->next;
        close(p->rd);
        close(p->wr);
        free(p);
    }
    for (int k = 0; k < UR_CLASSES; k++) {
        while (u->free[k]) {
            struct ur_send *s = u->free[k];
            u->free[k] = s->next;
            free(s);
        }
    }
    while (u->big) {
        struct ur_send *s = u->big;
        u->big = s->next;
        free(s);
    }
    free(u->fds);
    free(u->sent);
    free(u->arms);
    free(u->chains);
    free(u->fdarms);
    if (ur_bound == u) {
        ur_bound = NULL;
        net_loop_ring(NULL, NULL, NULL);
    }
    free(u);
}
