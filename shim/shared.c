/* Shared blobs, for shared.goose, on every platform: byte blobs any thread
   makes at run time and many threads read, counted so the last release frees
   them. A broker can encode a publication once and hand each subscriber's
   worker a reference, instead of a copy through each mailbox.

   A blob lives in a slot of one process-wide table, and a handle is the
   slot and the generation the slot had when the blob was put, as
   handle.goose's are: generation << 32 | slot, never 0 or negative. Each
   slot packs its generation and its blob's count in one atomic word, so
   every call checks the generation and changes the count in one
   compare-and-swap. The last release advances the generation in the same
   step, so a handle kept past it, or a forged one, is refused, even once
   the slot holds another blob, rather than read. The table grows in chunks
   that never move, so a lookup takes no lock; only a put and a last release
   take the free list's.

   A blob's bytes never change after shared_put, and a reference travels to
   another thread only through something that orders memory, such as a
   mailbox or queue, so readers need no lock. Every retain is still the
   caller's to match with one release.

   Every function returns 0 or more on success and -code on failure, where
   code is a Linux errno value, as the other shims' do. None keeps a pointer
   into Goose memory after it returns. */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdatomic.h>
#include <stdbool.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#else
#include <errno.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>
#endif

#include "goose.h"

#define SHARED_EINVAL 22
#define SHARED_ENOMEM 12
#define SHARED_EIO 5

typedef struct { const uint8_t *data; int64_t len; } shared_bytes;

/* A slot: word is generation << 32 | references, and a slot whose count is
   0 holds no blob. A slot's first generation is 1; one that was never used
   reads 0, which no handle has. Generations stay below 2^31, so that a
   handle is positive. */
typedef struct {
    _Atomic uint64_t word;
    _Atomic(uint8_t *) data;
    _Atomic int64_t len;
    uint32_t next;              /* the next free slot, under the lock */
} shared_slot;

#define SHARED_CHUNK 4096
#define SHARED_CHUNKS 4096      /* up to 16M blobs at once */
#define SHARED_NONE UINT32_MAX
#define SHARED_GEN_MAX 0x7FFFFFFFu

static _Atomic(shared_slot *) shared_chunks[SHARED_CHUNKS];
static uint32_t shared_free = SHARED_NONE;     /* under the lock */
static uint32_t shared_used;                   /* slots ever handed out, under the lock */

/* The lock guards only the free list: a put and a last release take it for
   a few instructions, and lookups never do. It's the platform's mutex, as
   mail.c's, not a spinlock: uncontended both cost one atomic, but a program
   often runs more threads than cores (Campfire: workers, its broker and a
   checkpointer on 4 CPUs), where a spinning waiter whose holder was
   preempted burns its whole time slice, and a new chunk's calloc and page
   faults (once per 4096 slots) run under the lock. A mutex sleeps instead. */
#ifdef _WIN32
#include <windows.h>
static SRWLOCK shared_lock = SRWLOCK_INIT, shared_files_lock = SRWLOCK_INIT;
static void shared_lock_take(void) { AcquireSRWLockExclusive(&shared_lock); }
static void shared_lock_drop(void) { ReleaseSRWLockExclusive(&shared_lock); }
static void shared_files_take(void) { AcquireSRWLockExclusive(&shared_files_lock); }
static void shared_files_drop(void) { ReleaseSRWLockExclusive(&shared_files_lock); }
#else
#include <pthread.h>
static pthread_mutex_t shared_lock = PTHREAD_MUTEX_INITIALIZER, shared_files_lock = PTHREAD_MUTEX_INITIALIZER;
static void shared_lock_take(void) { pthread_mutex_lock(&shared_lock); }
static void shared_lock_drop(void) { pthread_mutex_unlock(&shared_lock); }
static void shared_files_take(void) { pthread_mutex_lock(&shared_files_lock); }
static void shared_files_drop(void) { pthread_mutex_unlock(&shared_files_lock); }
#endif

static uint32_t shared_next_gen(uint32_t gen) { return gen >= SHARED_GEN_MAX ? 1 : gen + 1; }

/* h's slot, or NULL for a handle that names none. Its generation is gen. */
static shared_slot *shared_slot_of(int64_t h, uint32_t *gen) {
    if (h <= 0) return NULL;
    uint32_t slot = (uint32_t)h;
    *gen = (uint32_t)((uint64_t)h >> 32);
    if (*gen == 0 || slot >= (uint32_t)SHARED_CHUNK * SHARED_CHUNKS) return NULL;
    shared_slot *chunk = atomic_load_explicit(&shared_chunks[slot / SHARED_CHUNK], memory_order_acquire);
    return chunk ? &chunk[slot % SHARED_CHUNK] : NULL;
}

/* Adds n references to h's blob, and returns its slot, or NULL for a handle
   that isn't a live blob's, or a count past 2^32 - 1. Acquire: the caller
   then reads the blob's bytes. */
static shared_slot *shared_acquire(int64_t h, int64_t n) {
    uint32_t gen;
    shared_slot *s = shared_slot_of(h, &gen);
    if (!s || n < 1) return NULL;
    uint64_t w = atomic_load_explicit(&s->word, memory_order_relaxed);
    do {
        uint64_t refs = (uint32_t)w;
        if ((uint32_t)(w >> 32) != gen || refs == 0 || (uint64_t)n > UINT32_MAX - refs) return NULL;
    } while (!atomic_compare_exchange_weak_explicit(&s->word, &w, w + (uint64_t)n,
                                                    memory_order_acquire, memory_order_relaxed));
    return s;
}

/* shared_put's, for len bytes already malloc'd, which the blob takes over,
   or frees on failure. */
static int64_t shared_put_owned(uint8_t *bytes, int64_t len, int64_t refs) {
    shared_lock_take();
    uint32_t slot = shared_free;
    if (slot != SHARED_NONE) {
        shared_slot *chunk = atomic_load_explicit(&shared_chunks[slot / SHARED_CHUNK], memory_order_relaxed);
        shared_free = chunk[slot % SHARED_CHUNK].next;
    } else if (shared_used < (uint32_t)SHARED_CHUNK * SHARED_CHUNKS) {
        slot = shared_used;
        if (slot % SHARED_CHUNK == 0) {
            shared_slot *chunk = calloc(SHARED_CHUNK, sizeof *chunk);
            if (!chunk) slot = SHARED_NONE;
            else atomic_store_explicit(&shared_chunks[slot / SHARED_CHUNK], chunk, memory_order_release);
        }
        if (slot != SHARED_NONE) shared_used++;
    }
    shared_lock_drop();
    if (slot == SHARED_NONE) {
        free(bytes);
        return -SHARED_ENOMEM;
    }
    shared_slot *s = &atomic_load_explicit(&shared_chunks[slot / SHARED_CHUNK], memory_order_relaxed)[slot % SHARED_CHUNK];
    atomic_store_explicit(&s->data, bytes, memory_order_relaxed);
    atomic_store_explicit(&s->len, len, memory_order_relaxed);
    uint32_t gen = (uint32_t)(atomic_load_explicit(&s->word, memory_order_relaxed) >> 32);
    if (gen == 0) gen = 1;
    /* Release: whoever acquires the blob by this handle sees its bytes. */
    atomic_store_explicit(&s->word, (uint64_t)gen << 32 | (uint64_t)refs, memory_order_release);
    return (int64_t)((uint64_t)gen << 32 | slot);
}

/* Copies data into a new blob with refs references and returns its handle,
   or -EINVAL for refs < 1 or past 2^32 - 1, -ENOMEM. */
int64_t shared_put(shared_bytes data, int64_t refs) {
    if (data.len < 0 || refs < 1 || refs > (int64_t)UINT32_MAX) return -SHARED_EINVAL;
    uint8_t *bytes = malloc(data.len ? (size_t)data.len : 1);
    if (!bytes) return -SHARED_ENOMEM;
    if (data.len) memcpy(bytes, data.data, (size_t)data.len);
    return shared_put_owned(bytes, data.len, refs);
}

/* The blob's length, or -EINVAL for a handle that isn't a live blob's. */
int64_t shared_len(int64_t h) {
    uint32_t gen;
    shared_slot *s = shared_slot_of(h, &gen);
    if (!s) return -SHARED_EINVAL;
    uint64_t w = atomic_load_explicit(&s->word, memory_order_acquire);
    if ((uint32_t)(w >> 32) != gen || (uint32_t)w == 0) return -SHARED_EINVAL;
    /* The slot outlives its blobs, so this reads no freed memory. A stale
       handle's last release and another put can come between the check and
       the read, so the generation is checked again after it. */
    int64_t len = atomic_load_explicit(&s->len, memory_order_relaxed);
    atomic_thread_fence(memory_order_acquire);
    w = atomic_load_explicit(&s->word, memory_order_relaxed);
    if ((uint32_t)(w >> 32) != gen || (uint32_t)w == 0) return -SHARED_EINVAL;
    return len;
}

/* Adds n references, or -EINVAL for a handle that isn't a live blob's, n < 1,
   or a count past 2^32 - 1. */
int32_t shared_retain(int64_t h, int64_t n) {
    return shared_acquire(h, n) ? 0 : -SHARED_EINVAL;
}

/* Drops one reference, freeing the blob with its last, which advances the
   slot's generation and frees the slot. Returns the references left, or
   -EINVAL for a handle that isn't a live blob's. */
int64_t shared_release(int64_t h) {
    uint32_t gen;
    shared_slot *s = shared_slot_of(h, &gen);
    if (!s) return -SHARED_EINVAL;
    uint64_t w = atomic_load_explicit(&s->word, memory_order_relaxed);
    uint64_t next;
    do {
        uint32_t refs = (uint32_t)w;
        if ((uint32_t)(w >> 32) != gen || refs == 0) return -SHARED_EINVAL;
        next = refs == 1 ? (uint64_t)shared_next_gen(gen) << 32 : w - 1;
    } while (!atomic_compare_exchange_weak_explicit(&s->word, &w, next,
                                                    memory_order_acq_rel, memory_order_relaxed));
    if ((uint32_t)next != 0) return (uint32_t)next;
    free(atomic_load_explicit(&s->data, memory_order_relaxed));
    atomic_store_explicit(&s->data, NULL, memory_order_relaxed);
    shared_lock_take();
    s->next = shared_free;
    shared_free = (uint32_t)h;
    shared_lock_drop();
    return 0;
}

/* Appends bytes [from, to) of the blob to out. Returns 0, or -EINVAL for a
   handle that isn't a live blob's or a range outside it, with nothing
   appended. It holds a reference of its own while it copies: a caller's
   would do, but a stale handle has none, and another thread's last release
   could free the bytes mid-copy. */
int32_t shared_append(int64_t h, int64_t from, int64_t to, gs_rref out) {
    shared_slot *s = shared_acquire(h, 1);
    if (!s) return -SHARED_EINVAL;
    int64_t len = atomic_load_explicit(&s->len, memory_order_relaxed);
    int32_t r = -SHARED_EINVAL;
    if (from >= 0 && to >= from && to <= len) {
        gs_bld_append(out, atomic_load_explicit(&s->data, memory_order_relaxed) + from, to - from);
        r = 0;
    }
    shared_release(h);
    return r;
}

/* shared_append's, for a caller that holds a reference to the blob, which
   keeps its bytes in place: it only reads the slot, so threads that copy one
   blob at once don't take turns at its count's cache line. */
int32_t shared_append_held(int64_t h, int64_t from, int64_t to, gs_rref out) {
    uint32_t gen;
    shared_slot *s = shared_slot_of(h, &gen);
    if (!s) return -SHARED_EINVAL;
    uint64_t w = atomic_load_explicit(&s->word, memory_order_relaxed);
    if ((uint32_t)(w >> 32) != gen || (uint32_t)w == 0) return -SHARED_EINVAL;
    int64_t len = atomic_load_explicit(&s->len, memory_order_relaxed);
    if (from < 0 || to < from || to > len) return -SHARED_EINVAL;
    gs_bld_append(out, atomic_load_explicit(&s->data, memory_order_relaxed) + from, to - from);
    return 0;
}

/* The process's files, for file.goose's serve_cached: one blob for each path
   a worker cached, holding the version of the file its tag names (size,
   modification time, its nanoseconds, and inode, as net_file_open gives
   them), so that every worker serving a file shares one copy of its bytes.
   The table holds a reference to each blob, and each worker that caches the
   version holds another, which it copies from with shared_append_held. A
   newer version takes an entry's place, and the last worker that moves on
   to it frees the old. Entries stay, as a worker's cache keeps its paths.
   The table's lock is taken only when a worker reads a file in, never on a
   request served from its cache. */
typedef struct { const int64_t *data; int64_t len; } shared_i64s;
typedef struct { uint8_t *name; int64_t len; uint64_t hash; int64_t tag[4]; int64_t h; } shared_file_entry;
static shared_file_entry *shared_files;        /* open addressing, under shared_files_lock */
static int64_t shared_files_cap, shared_files_n;

/* The platform shim's (net.c, kqueue.c, net_win.c); its buffer is this. */
typedef struct { uint8_t *data; int64_t len; } shared_buf;
int64_t net_file_read(int64_t fd, shared_buf buf, int64_t off);

static uint64_t shared_hash(shared_bytes b) {
    uint64_t x = 14695981039346656037ull;
    for (int64_t i = 0; i < b.len; i++) x = (x ^ b.data[i]) * 1099511628211ull;
    return x;
}

/* name's entry, or the empty one where it would go. The table has room. */
static shared_file_entry *shared_file_at(shared_bytes name, uint64_t hash) {
    uint64_t mask = (uint64_t)shared_files_cap - 1;
    for (uint64_t i = hash & mask;; i = (i + 1) & mask) {
        shared_file_entry *e = &shared_files[i];
        if (!e->name || (e->hash == hash && e->len == name.len && memcmp(e->name, name.data, (size_t)name.len) == 0))
            return e;
    }
}

/* Makes room for one more entry. False when out of memory. */
static int shared_files_room(void) {
    if (2 * (shared_files_n + 1) <= shared_files_cap) return 1;
    int64_t cap = shared_files_cap ? 2 * shared_files_cap : 64;
    shared_file_entry *old = shared_files, *t = calloc((size_t)cap, sizeof *t);
    if (!t) return 0;
    int64_t was = shared_files_cap;
    shared_files = t;
    shared_files_cap = cap;
    for (int64_t i = 0; i < was; i++)
        if (old[i].name) *shared_file_at((shared_bytes){ old[i].name, old[i].len }, old[i].hash) = old[i];
    free(old);
    return 1;
}

/* The table's blob for name, retained for the caller, if it holds the
   version tag names; 0 otherwise. Under the lock. */
static int64_t shared_file_held(shared_bytes name, uint64_t hash, const int64_t *tag) {
    if (!shared_files_cap) return 0;
    shared_file_entry *e = shared_file_at(name, hash);
    if (!e->name || memcmp(e->tag, tag, sizeof e->tag) != 0) return 0;
    return shared_acquire(e->h, 1) ? e->h : 0;
}

/* The blob of the file at name, open as fd, of len bytes in the version tag
   names: the table's, or else read from fd into a new blob that takes the
   place of any other version in the table. Returns its handle, retained for
   the caller, or -code: EINVAL, ENOMEM, EIO for a read that ends short, as
   for a file cut short meanwhile, or the read's error. Workers that read
   one version at once each read it, and the first to put it wins. */
int64_t shared_file(shared_bytes name, shared_i64s tag, int64_t fd, int64_t len) {
    if (name.len < 0 || len < 0 || tag.len != 4) return -SHARED_EINVAL;
    uint64_t hash = shared_hash(name);
    shared_files_take();
    int64_t h = shared_file_held(name, hash, tag.data);
    shared_files_drop();
    if (h) return h;
    uint8_t *bytes = malloc(len ? (size_t)len : 1);
    if (!bytes) return -SHARED_ENOMEM;
    int64_t got = len ? net_file_read(fd, (shared_buf){ bytes, len }, 0) : 0;
    if (got != len) {
        free(bytes);
        return got < 0 ? got : -SHARED_EIO;
    }
    /* The table's reference and the caller's. */
    int64_t mine = shared_put_owned(bytes, len, 2);
    if (mine < 0) return mine;
    int64_t theirs = 0, old = 0;
    int placed = 0;
    shared_files_take();
    if (shared_files_room()) {
        theirs = shared_file_held(name, hash, tag.data);
        shared_file_entry *e = shared_file_at(name, hash);
        if (!theirs && !e->name) {
            uint8_t *copy = malloc(name.len ? (size_t)name.len : 1);
            if (copy) {
                if (name.len) memcpy(copy, name.data, (size_t)name.len);
                *e = (shared_file_entry){ copy, name.len, hash, { 0 }, 0 };
                shared_files_n++;
            }
        }
        if (!theirs && e->name) {
            old = e->h;
            memcpy(e->tag, tag.data, sizeof e->tag);
            e->h = mine;
            placed = 1;
        }
    }
    shared_files_drop();
    if (old) shared_release(old);
    if (placed) return mine;
    /* Another worker put this version first, or the table is out of memory
       and the caller keeps the blob's only reference. */
    shared_release(mine);
    if (!theirs) return mine;
    shared_release(mine);
    return theirs;
}

/* Gathered sends, on a loop's thread: while the loop gathers for a
   connection (shared.goose decides when, and calls shared_defer only then),
   shared_defer records a blob's range at an offset into the loop's write
   buffer, retained, instead of copying it there. The loop names its write
   buffer once, with shared_gather, and a range sent to any other buffer,
   such as a handler's own, is copied into it as before. epoll's loop
   sends the buffer and the ranges with one sendmsg, and what the socket
   doesn't take, shared_flatten copies out; either way shared_settle
   releases the ranges. A ring's loop hands the buffer and the ranges to its
   send as a claim (shared_claim_take), which the ring frees once the bytes
   have gone or the connection closed. The loops gather only while they
   drive a connection, and settle or hand on every range before the turn
   ends, so none outlives the connection it was deferred on. A piece's
   reference keeps its bytes, d, in place until its release. */
typedef struct { int64_t at; int64_t h; const uint8_t *d; int64_t n; } shared_piece;
static _Thread_local struct { shared_piece *p; int64_t n, cap, bytes; const gs_rhdr *buf; } gather;

void shared_settle(void) {
    for (int64_t i = 0; i < gather.n; i++) shared_release(gather.p[i].h);
    gather.n = 0;
    gather.bytes = 0;
}

/* Settles, then names buf as the loop's write buffer, which shared_defer
   defers into, or none if off. */
void shared_gather(uint8_t on, gs_rref buf) {
    shared_settle();
    gather.buf = on ? buf.hdr : NULL;
}

/* Bytes deferred since the last settle. */
int64_t shared_pending(void) { return gather.bytes; }

/* At most this many bytes deferred between settles, past which ranges are
   copied: a ring send's length is 32 bits. */
#define SHARED_DEFER_MAX ((int64_t)1 << 30)

/* Defers bytes [from, to) of the blob at the end of out, the loop's write
   buffer. Returns 1, or 0 when the loop isn't gathering into out, for the
   caller to copy, or -EINVAL as shared_append. */
int32_t shared_defer(int64_t h, int64_t from, int64_t to, gs_rref out) {
    int on = gather.buf && out.hdr == gather.buf;
    if (on && gather.n == gather.cap) {
        int64_t cap = gather.cap ? 2 * gather.cap : 64;
        shared_piece *p = realloc(gather.p, (size_t)cap * sizeof *p);
        if (p) {
            gather.p = p;
            gather.cap = cap;
        }
    }
    /* Not gathering into out, or out of memory: the caller copies the range. */
    if (!on || gather.n == gather.cap) {
        int64_t len = shared_len(h);
        return len >= 0 && from >= 0 && to >= from && to <= len ? 0 : -SHARED_EINVAL;
    }
    shared_slot *s = shared_acquire(h, 1);
    if (!s) return -SHARED_EINVAL;
    int64_t len = atomic_load_explicit(&s->len, memory_order_relaxed);
    if (from < 0 || to < from || to > len || to == from || gather.bytes + (to - from) > SHARED_DEFER_MAX) {
        shared_release(h);
        if (from < 0 || to < from || to > len) return -SHARED_EINVAL;
        return to == from ? 1 : 0;
    }
    gather.p[gather.n++] = (shared_piece){ out.hdr->len, h, atomic_load_explicit(&s->data, memory_order_relaxed) + from, to - from };
    gather.bytes += to - from;
    return 1;
}

/* Calls f for each run of the write buffer buf and the deferred ranges,
   in order, from offset skip of the whole; stops when f returns 0. A
   piece's offset is where buf ended when it was deferred, and buf only
   grows until the settle, but a run is still kept within buf: these bytes
   go to a peer. */
static void shared_runs(shared_bytes buf, int64_t skip, int (*f)(void *, const uint8_t *, int64_t), void *arg) {
    int64_t at = 0;
    for (int64_t i = 0; i <= gather.n; i++) {
        int64_t end = i < gather.n ? gather.p[i].at : buf.len;
        if (end > buf.len) end = buf.len;
        if (end < at) end = at;
        for (int k = 0; k < 2; k++) {
            const uint8_t *d; int64_t n;
            if (k == 0) { d = buf.data + at; n = end - at; at = end; }
            else if (i < gather.n) { d = gather.p[i].d; n = gather.p[i].n; }
            else break;
            if (skip >= n) { skip -= n; continue; }
            if (!f(arg, d + skip, n - skip)) return;
            skip = 0;
        }
    }
}

typedef struct { uint8_t *data; int64_t len; } shared_out;

static int shared_copy_run(void *arg, const uint8_t *d, int64_t n) {
    shared_out *o = arg;
    if (n > o->len) n = o->len;
    if (n > 0) memcpy(o->data, d, (size_t)n);
    o->data += n;
    o->len -= n;
    return o->len > 0;
}

/* Copies the write buffer and deferred ranges from offset skip of the
   whole into out, as much as fits, then settles. Returns the bytes
   copied. */
int64_t shared_flatten(shared_bytes buf, int64_t skip, shared_out out) {
    int64_t cap = out.len;
    shared_runs(buf, skip, shared_copy_run, &out);
    shared_settle();
    return cap - out.len;
}

/* A ring's gathered send (shim/uring.c, shim/ring_epoll.c, shim/iocp.c), which outlives
   the call that queued it: a copy of the write buffer, and the deferred
   ranges' references, moved from the loop's list, all in one allocation.
   runs, in order, point into the copy and the blobs. shared_claim_free
   releases the references once the ring is done with the bytes. */
typedef struct { const uint8_t *d; int64_t n; } shared_run;
typedef struct shared_claim {
    int64_t len;
    int64_t nruns, nrefs;
    int64_t *refs;          /* the ranges' handles */
    shared_run runs[];
} shared_claim;

static int shared_claim_run(void *arg, const uint8_t *d, int64_t n) {
    shared_claim *c = arg;
    if (n > 0) {
        c->runs[c->nruns++] = (shared_run){ d, n };
        c->len += n;
    }
    return 1;
}

/* Takes the write buffer, len bytes at data, and the deferred ranges into a claim, leaving
   none deferred. NULL when out of memory, with the ranges settled. */
shared_claim *shared_claim_take(const uint8_t *data, int64_t len) {
    int64_t n = gather.n;
    size_t runs = (size_t)(2 * n + 1);
    shared_claim *c = malloc(sizeof *c + runs * sizeof(shared_run) + (size_t)n * sizeof(int64_t) + (size_t)len);
    if (!c) {
        shared_settle();
        return NULL;
    }
    c->refs = (int64_t *)(void *)(c->runs + runs);
    uint8_t *copy = (uint8_t *)(c->refs + n);
    if (len) memcpy(copy, data, (size_t)len);
    c->len = 0;
    c->nruns = 0;
    shared_runs((shared_bytes){ copy, len }, 0, shared_claim_run, c);
    for (int64_t i = 0; i < n; i++) c->refs[i] = gather.p[i].h;
    c->nrefs = n;
    gather.n = 0;
    gather.bytes = 0;
    return c;
}

int64_t shared_claim_len(const shared_claim *c) { return c->len; }

/* Releases the claim's references, and frees it. */
void shared_claim_free(shared_claim *c) {
    for (int64_t i = 0; i < c->nrefs; i++) shared_release(c->refs[i]);
    free(c);
}

#ifndef _WIN32
#define SHARED_IOV 64
typedef struct { struct iovec v[SHARED_IOV]; int n; } shared_iovs;

/* Fills v with up to max runs of the claim from offset off. Returns how
   many. */
int32_t shared_claim_iov(const shared_claim *c, int64_t off, struct iovec *v, int32_t max) {
    int32_t k = 0;
    for (int64_t i = 0; i < c->nruns && k < max; i++) {
        int64_t n = c->runs[i].n;
        if (off >= n) {
            off -= n;
            continue;
        }
        v[k++] = (struct iovec){ (void *)(c->runs[i].d + off), (size_t)(n - off) };
        off = 0;
    }
    return k;
}

/* Maps a failed send's errno to the Linux numbers the loops tell apart
   (sys.goose). */
static int64_t shared_send_err(void) {
    if (errno == EAGAIN || errno == EWOULDBLOCK) return -11;
    if (errno == EINTR) return -4;
    return -32;
}

/* Sends the claim from offset off on socket fd, in one sendmsg of up to 64
   runs. Returns the bytes sent, or -errno as shared_send. */
int64_t shared_claim_send(int32_t fd, const shared_claim *c, int64_t off) {
    struct iovec v[SHARED_IOV];
    struct msghdr m = { .msg_iov = v, .msg_iovlen = (size_t)shared_claim_iov(c, off, v, SHARED_IOV) };
    ssize_t r = sendmsg(fd, &m, MSG_NOSIGNAL);
    return r >= 0 ? r : shared_send_err();
}

static int shared_iov_run(void *arg, const uint8_t *d, int64_t n) {
    shared_iovs *iov = arg;
    if (n == 0) return 1;
    iov->v[iov->n++] = (struct iovec){ (void *)d, (size_t)n };
    return iov->n < SHARED_IOV;
}

/* Sends what follows offset skip of the write buffer and deferred ranges on
   socket fd, in one sendmsg of up to 64 runs. Returns the bytes sent, or
   -errno. */
int64_t shared_send(int32_t fd, shared_bytes buf, int64_t skip) {
    shared_iovs iov = { .n = 0 };
    shared_runs(buf, skip, shared_iov_run, &iov);
    struct msghdr m = { .msg_iov = iov.v, .msg_iovlen = (size_t)iov.n };
    ssize_t r = sendmsg(fd, &m, MSG_NOSIGNAL);
    return r >= 0 ? r : shared_send_err();
}
#else
int64_t shared_send(int32_t fd, shared_bytes buf, int64_t skip) { (void)fd; (void)buf; (void)skip; return -38; }

/* shared_claim_iov for WSASend. */
int32_t shared_claim_wsabuf(const shared_claim *c, int64_t off, WSABUF *v, int32_t max) {
    int32_t k = 0;
    for (int64_t i = 0; i < c->nruns && k < max; i++) {
        int64_t n = c->runs[i].n;
        if (off >= n) {
            off -= n;
            continue;
        }
        v[k++] = (WSABUF){ (ULONG)(n - off), (char *)(c->runs[i].d + off) };
        off = 0;
    }
    return k;
}
#endif

/* Not blobs either: the pages of a byte pool of HTTP/3's (h3.goose), which
   under a budget gives back what's freed, in runs of whole units from a
   multiple of unit on. That takes madvise as Linux has it, whose
   MADV_DONTNEED frees the pages at once, and pages that divide unit; elsewhere
   pages_align says -1, and the pool keeps what it had. */
int64_t pages_align(shared_bytes buf, int64_t unit) {
#ifdef __linux__
    int64_t page = sysconf(_SC_PAGESIZE);
    if (page > 0 && unit % page == 0) return (int64_t)(-(uintptr_t)buf.data % (uintptr_t)unit);
#endif
    (void)buf;
    (void)unit;
    return -1;
}

bool pages_give_back(shared_bytes buf) {
#ifdef __linux__
    /* The kernel refuses a start inside a page, but would round the length up,
       over the neighbor's bytes. */
    if (buf.len % sysconf(_SC_PAGESIZE) != 0) return false;
    return madvise((void *)buf.data, (size_t)buf.len, MADV_DONTNEED) == 0;
#else
    (void)buf;
    return false;
#endif
}

/* Without this, the kernel could back a run's room with a huge page, and keep
   all of it for as long as any of it is in use. The part of a page at either
   end is the neighbors' too, which it serves as well. */
void pages_small(shared_bytes buf) {
#ifdef __linux__
    uintptr_t in = (uintptr_t)buf.data % (uintptr_t)sysconf(_SC_PAGESIZE);
    madvise((void *)(buf.data - in), (size_t)buf.len + in, MADV_NOHUGEPAGE);
#else
    (void)buf;
#endif
}

/* Nor this, the one other value the workers share: each one's share of
   Config.memory_budget, which http::run works out once and sets before it
   spawns them, and each loop reads as it starts (budget.goose); -2 outside
   run. The spawn orders the write before the reads. */
static _Atomic int64_t budget_share = -2;

void budget_share_set(int64_t share) { atomic_store(&budget_share, share); }
int64_t budget_share_get(void) { return atomic_load(&budget_share); }
