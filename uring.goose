// serve, the completion loop: each worker has its own ring (io_uring on Linux,
// a completion port on Windows, an emulation over epoll or kqueue elsewhere), and its own SO_REUSEPORT listeners on Linux
// (net_listen), and nothing else is shared between workers. A multishot
// accept takes each listener's connections, and a multishot receive per
// connection fills the ring's provided buffers. The sends a pass over the
// completions queues go to the kernel together, in the next wait.
namespace http;

import std;
import os;
import sys;
import message;
import ring;
import h2;
import shared;
import budget;

// A request's tag: the connection's slot in the low 32 bits and a
// generation above, so a completion that arrives after its connection
// closed isn't taken for one of the slot's next connection. The listeners'
// slots are ones no connection gets: Config.port's is RING_LISTENER, and
// Config.listeners[k]'s RING_WAKE - 1 - k.
let RING_LISTENER: u64 = 0xFFFFFFFF;
// The tag of the waker's completions (ring_waker): mail in the box, or a stop.
let RING_WAKE: u64 = 0xFFFFFFFE;
// The tag of an outbound socket's readiness, which wait_socket armed on the
// ring (ring_bind): RING_WAKE - MAX_LISTENERS - 1, below the listeners', so
// it's no connection's.
let RING_SOCKET: u64 = 0xFFFFFFFA;

// The bytes of h2 frames a TLS connection seals at a time (Config.h2_pass):
// four records, small enough to stay in a core's cache between written and
// sealed.
let H2_SEAL: i64 = 65536;

// About the bytes of an h2 connection's output that its socket takes at once
// before the ring loop turns to its other work, and what the client sent
// meanwhile: a response through MORE may have no end (pump_h2).
let H2_TURN: i64 = 1 << 20;

// Config.h2_pass, or for 0, 2 MiB shared by the workers, from 64 KiB to 1
// MiB in whole H2_SEAL pieces: a pass and the socket buffers it fills stay
// within a worker's share of a cache that many workers share, and a send
// costs more than its bytes where they are few.
fn h2_pass_of(cfg: Config) -> i64 {
    guard cfg.h2_pass <= 0 else { return cfg.h2_pass; }
    return min(max(2097152 / worker_count(cfg), H2_SEAL), 1048576) / H2_SEAL * H2_SEAL;
}

// The most due waits a pass answers; the rest stay due, so the next pass
// doesn't block. A pass that answered them all sent the answers in one enter,
// the clients' next requests waited unread behind it and fell due together
// again, and the connections bunched into one wave a cycle while the worker
// idled between waves (docs/decision-history.md).
let TIMERS_A_PASS: i64 = 64;

fn ring_listener_tag(k: i64) -> u64 {
    return if k == 0 { RING_LISTENER } else { RING_WAKE - (k as u64) };
}

// Between completions, a connection holds what it couldn't answer yet as a
// run of the worker's spill pool. Its responses wait in the ring, which
// sends them in order.
struct RingConn<S> {
    fd:      i32,       // -1 while the slot is free
    tag:     u64,
    state:   u8,
    tls:     i32 = -1,  // a TLS connection's slot in the TlsServer (http.tls); -1 for none
    queued:  i64,       // bytes given to ring_send and not yet sent
    reading: bool,      // its multishot receive is queued
    stalled: bool,      // stopped reading, with held to answer (pump)
    h2:      i32 = -1,  // an h2 connection's H2Conn, in the worker's pool; -1 for HTTP/1.1,
    // and -2 for HTTP/1.1 that a TLS handshake's ALPN chose
    deadline: i64,         // the time after which the sweep closes it
    x:        Exchange<S>, // the request in progress past its handler's REQUEST call
    held:     u8[:],       // received and not yet answered
}

// Serves HTTP as cfg says, answering each request with H, until a call fails
// or stop ends it, and returns its error, with every socket it opened
// closed.
fn serve<H>(cfg: Config) -> Error {
    guard !cfg.head_first else { return Error { call: "head_first", code: EINVAL }; }
    return serve(cfg, false) { ev, st, out => whole(ev, out, H); };
}

// serve(cfg), with a handler H that's called for each Event of a request,
// with the request's state, which starts as fresh.
fn serve<S, H>(cfg: Config, fresh: S) -> Error {
    var plain = NoTls {};
    return ring_loop(cfg, fresh, plain, H);
}

// A client accepted from listener k that waits for a place (ring_loop).
struct Held { k: i64, fd: i32 }

// serve(cfg, fresh), with tls, a NoTls or http.tls's TlsServer, the TLS of
// the listeners that serve it. A TLS connection's received bytes are
// decrypted before they're answered, and wbuf is sealed in its place before
// it's queued (flush), so that every byte TLS makes goes out through the
// ring, in order with the connection's other sends.
fn ring_loop<S, H>(cfg: Config, fresh: S, tls) -> Error {
    // A stop is final: a loop started after one serves nobody, nor will another
    // that open_listeners opened sockets for.
    guard stops() == 0 else {
        close_listeners();
        return Error { call: "", code: 0 };
    }
    net_worker_start();
    defer net_file_unwatch();
    guard is_field_value(cfg.server) else { return Error { call: "server", code: EINVAL }; }
    guard cfg.listeners.len == 0 || !starts_with(cfg.address, "unix:") else {
        return Error { call: "listeners", code: EINVAL };
    }
    // A completion port keeps one listener's accept.
    guard cfg.listeners.len < ring_listeners() else { return Error { call: "listeners", code: ENOSYS }; }
    // A connection would be blocked with nothing queued, and no send left to
    // complete and end that.
    guard cfg.max_queued > 0 else { return Error { call: "max_queued", code: EINVAL }; }
    guard !(cfg.require_ring && cfg.emulate_ring) else { return Error { call: "io_uring", code: EINVAL }; }
    // The listeners' modes, Config.port's first.
    var h2c_at: bool[..MAX_LISTENERS + 1] = [];
    var tls_at: bool[..MAX_LISTENERS + 1] = [];
    var h3_at:  bool[..MAX_LISTENERS + 1] = [];
    for k in cfg.listeners.len + 1 {
        let h2c = if k == 0 { cfg.h2c } else { cfg.listeners[k - 1].h2c };
        let secure = if k == 0 { cfg.tls } else { cfg.listeners[k - 1].tls };
        let h3 = if k == 0 { cfg.h3 } else { cfg.listeners[k - 1].h3 };
        // Windows, which has no sendfile, serves no TLS so far.
        guard !secure || net_sendfile(-1, -1, 0, 0) != -ENOSYS else { return Error { call: "tls", code: ENOSYS }; }
        // h2c is h2 by prior knowledge, over TCP; over TLS, ALPN chooses it.
        guard !secure || !h2c && tls_serves(tls) else { return Error { call: "tls", code: EINVAL }; }
        guard !h3 || secure && h3_serves(tls) else { return Error { call: "h3", code: EINVAL }; }
        h3_at.push(h3);
        h2c_at.push(h2c);
        tls_at.push(secure);
    }
    if cfg.require_ring {
        let probe = ring_probe();
        guard probe == 0 else { return Error { call: "io_uring", code: -probe }; }
    }
    let budgeted = budget_blocked(cfg);
    guard budgeted.code == 0 else { return budgeted; }
    var lfds: i32[..MAX_LISTENERS + 1] = [];
    fn close_own() {
        for fd in lfds { if fd >= 0 { net_close(fd); } }
    }
    for k in cfg.listeners.len + 1 {
        let fd, listening = listen_on(cfg, k);
        guard fd >= 0 else {
            close_own();
            return listening;
        }
        lfds.push(fd);
    }
    let r = ring_create(cfg.ring_entries, cfg.ring_buffers, cfg.ring_buffer_size,
                        (if cfg.emulate_ring { RING_EMULATE } else if cfg.require_ring { RING_REQUIRE } else { 0 })
                        | (if cfg.ring_direct { RING_DIRECT } else { 0 }));
    guard r >= 0 else {
        close_own();
        return Error { call: "io_uring", code: -r };
    }
    let waker = ring_waker(r, RING_WAKE);
    guard waker >= 0 else {
        close_own();
        ring_destroy(r);
        return Error { call: "waker", code: -waker };
    }
    net_stop_watch(waker);
    let box, opened = open_waiting(cfg, waker);
    guard opened.code == 0 else {
        close_waiting(box, waker);
        close_own();
        ring_destroy(r);
        return opened;
    }
    let waiting = box.handle.slot >= 0;
    if waiting || h3_serves(tls) { ring_bind(r, RING_SOCKET); }
    // HTTP/3's UDP sockets are armed on the ring (net_arm), which IOCP can't
    // do: ENOSYS there.
    if h3_serves(tls) {
        for k in lfds.len {
            if !h3_at[k] { continue; }
            let opened3 = h3_listen(tls, cfg, k);
            guard opened3.code == 0 else {
                h3_end(tls, H);
                close_own();
                ring_destroy(r);
                close_waiting(box, waker);
                return opened3;
            }
        }
    }
    timer_reset(wait_timers, if waiting { cfg.max_waiting } else { 0 });
    let nothing = Request { .. };
    let none = Event { kind: NO_EVENT, req: nothing, data: "", whole: false, trailers: "" };
    // Whether each listener's multishot accept is queued. One ends when the
    // worker reaches cfg.max_conns with no connection quiet (place), and
    // on an error such as EMFILE. Then it's queued again once a connection
    // closes, or at the next sweep, with no client held.
    var accepting:     bool[..MAX_LISTENERS + 1] = [];
    var accept_failed: bool[..MAX_LISTENERS + 1] = [];
    for fd, k in lfds {
        ring_accept(r, fd, ring_listener_tag(k));
        accepting.push(true);
        accept_failed.push(false);
    }

    var stopping = false;
    var stop_by: i64 = 0;
    reusable[] var spill: u8[>..] = [];
    reusable var conns: RingConn<S>[>..] = [];
    // The tags of connections whose receive ended and waits to be queued
    // again (rearm), oldest from parked_at. One may have closed, or be
    // reading again, since.
    var parked: u64[>..] = [];
    var parked_at = 0;
    // Files count toward read backpressure but don't occupy send buffers
    // in the loop. Several can be in flight on one connection.
    var file_bytes: i64[>..] = [];
    // Each slot's bytes unacknowledged at the last sweep (acked), or
    // negative for none.
    var unacked:  i32[>..] = [];
    var shedding: u64[>..] = [];
    // The h2 connections whose streams have more to write, after H2_TURN
    // that the socket took at once (pump_h2).
    var again: u64[>..] = [];
    var open = 0;
    // At cfg.max_conns, the connections that may give way (Quiet), the one
    // quiet longest last, whether a scan found them all, and whether it saw
    // one not read yet (roomy).
    var spare: Quiet[>..<] = [];
    var known = false;
    var unread = false;
    // With cfg.max_trusted, connections give way in guests' order.
    let guarded = cfg.max_trusted > 0;
    // Clients accepted at the cap, from held_at, placed after the pass's
    // other completions, which may hold a request from one that seemed
    // quiet, and while none gives way, held, as epoll leaves them in the
    // backlog: an accept in flight takes them all the same.
    var held: Held[>..<] = [];
    var held_at = 0;
    var rescan_at: i64 = 0;
    // How many connections gave way since the last scan (look_paid).
    var given = 0;
    // The generation of each connection, in its tag.
    var generation: u64 = 0;
    var closed = false;
    // h2c's connections and streams, empty unless a listener serves h2c;
    // the worker's scratch for them; and the stream a WAKE or TIMEOUT is
    // for, while resume hands it on.
    reusable var h2conns: H2Conn[>..] = [];
    reusable var h2streams: H2Stream<S>[>..] = [];
    let h2blank = h2_blank(fresh);
    let h2_pass = h2_pass_of(cfg);
    var h2out:    u8[>..] = [];
    var h2fields: u8[>..] = [];
    var h2pseudo: u8[>..] = [];
    var h2cookie: u8[>..] = [];
    var h2huff:   u8[>..] = [];
    var h2fb:     u8[>..] = [];
    var wake_at:  i64     = -1;
    var now = net_clock_ms();
    var next_sweep = now + 1000;
    // On the heap: as a 112-byte array in the loop's frame, it cost the
    // io_uring loop 10-25 user instructions per request.
    var common: u8[>..]         = [];
    var date_s: i64             = -1;
    var done:   Completion[256] =
        [Completion { tag: 0, res: 0, buf: -1, more: false, send: false }; 256];
    // The driven connection's bytes: rbuf[..rlen] is received and not yet
    // answered, and wbuf is answered and not yet queued to send.
    var rbuf: u8[>..] = [];
    rbuf.resize(read_buffer(cfg), 0);
    var rlen = 0;
    // Whether pump answers the connection's held input, which is its src
    // (replay).
    var replaying = false;
    var wbuf: u8[>..] = [];
    shared_name(wbuf);
    // A TLS connection's received records, and the plaintext they gave; and
    // wbuf sealed, sent whole (flush): in pieces, each a send of its own, it
    // cost the kernel more than the pieces saved.
    var wire:   u8[>..] = [];
    var plain:  u8[>..] = [];
    var sealed: u8[>..] = [];
    // Whether the driven connection answered a request or sent a response.
    var progress = false;
    // Whether a stream of an h2 connection moved (h2_answer), or h2_queued
    // gives it idle_ms, since its last touch.
    var streamed = false;

    // Cancels the accepts queued, at cfg.max_conns.
    fn stop_accepting() {
        for k in lfds.len { if accepting[k] { ring_cancel(r, ring_listener_tag(k)); } }
    }

    // A completion of listener k's accept. A multishot accept, the
    // emulation's, and direct descriptors' accepts in flight all take more
    // than the room left at cfg.max_conns: past it, the client is held.
    fn accepted(k: i64, cq: Completion) {
        if !cq.more { accepting[k] = false; }
        let fd = cq.res;
        if fd < 0 {
            // EMFILE, ENFILE, or out of memory: try again later. The cancel
            // that ends a failed accept keeps its backoff.
            if fd != -ECANCELED {
                if !accept_failed[k] { report(Error { call: "accept", code: -fd }); }
                accept_failed[k] = true;
            }
            return;
        }
        accept_failed[k] = false;
        if stopping { net_close(fd); }
        else if open < cfg.max_conns && held_at == held.len { place(k, fd); }
        else { held.push(Held { k: k, fd: fd }); }
    }

    // Places the clients held while a quiet connection gives way to each,
    // and cancels the accepts while any is left. A connection whose
    // response was still sending at the scan falls quiet a pass later, when
    // its send completes: held clients look again every 10 ms, not at the
    // sweep.
    fn place_held() {
        if !guarded && known && now >= rescan_at {
            known = false;
            rescan_at = now + 10;
        }
        while held_at < held.len && (open < cfg.max_conns || room()) {
            place(held[held_at].k, held[held_at].fd);
            held_at++;
        }
        if held_at == held.len {
            held.clear();
            held_at = 0;
        } else {
            stop_accepting();
        }
    }

    // Gives client fd of listener k a connection, in the place of a quiet
    // one past cfg.max_conns.
    fn place(k: i64, fd: i32) {
        if open >= cfg.max_conns { give_way(spare.pop().i); }
        // A tag fits in 56 bits, and a free slot's is 0.
        generation = generation % 0xFFFFFF + 1;
        let i = conns.alloc_index(RingConn<S> { fd: fd, reading: true, deadline: now + cfg.request_ms, .. });
        let c .= conns[i];
        c.tag = (generation << 32) | (i as u64);
        c.x.stream.direct = true;
        c.x.stream.place = i as i32;
        if guarded { guest_new(i, now); }
        c.x.stream.later = MailAddress { box: box.handle, key: later_base(i) };
        if tls_at[k] {
            let t = tls_open(tls);
            // OpenSSL is out of memory: the client is turned away.
            guard t >= 0 else {
                net_close(fd);
                c.fd = -1;
                c.tag = 0;
                conns.free(i);
                return;
            }
            c.tls = t;
            // Files go through the record layer, read in pieces.
            c.x.stream.direct = false;
        }
        if h2c_at[k] { c.h2 = h2conns.alloc_index(h2_conn(cfg, now)) as i32; }
        ring_recv(r, fd, c.tag);
        open++;
        if open == cfg.max_conns && !room() { stop_accepting(); }
    }

    // When slot i's connection fell quiet (quiet_since), if it may give way
    // at cfg.max_conns, or NOT_QUIET: OPEN, with nothing received, unread,
    // or to send, between requests or with no h2 stream begun, and over TLS
    // before its handshake begins or after it ends. A receive parked, not
    // reading, may have left a request in the kernel, and one accepted in
    // this pass, whose deadline is now's request_ms, hasn't been read yet.
    fn quiet_at(i: i64) -> i64 {
        let c .= conns[i];
        guard c.fd >= 0 && c.state == OPEN && c.queued == 0 && c.held.len == 0 && c.reading else { return NOT_QUIET; }
        guard c.deadline != now + cfg.request_ms else { return NOT_YET; }
        if c.h2 >= 0 { return if h2_calm(h2conns[c.h2]) { quiet_since(c, !h2conns[c.h2].started, cfg) } else { NOT_QUIET }; }
        guard idle(c) && (c.tls < 0 || tls_quiet(tls, c.tls)) else { return NOT_QUIET; }
        return quiet_since(c, c.x.served == 0, cfg);
    }

    // As quiet_at, with cfg.max_trusted: any connection that isn't marked, in
    // guest_since's order.
    fn guest_at(i: i64) -> i64 {
        let c .= conns[i];
        guard c.fd >= 0 else { return NOT_QUIET; }
        let over = if c.h2 < 0 { guest_over(c) } else { c.state != OPEN || c.held.len == 0 && h2_calm(h2conns[c.h2]) && h2conns[c.h2].last_stream > 0 };
        return guest_since(guests[i], over && c.queued == 0, quiet_at(i), now);
    }

    // Puts the guests answered since the last call (guest_turns) first in
    // spare, which a scan before that may have filled with busy ones.
    fn take_turns() {
        // One answered again and again is in spare as often.
        if spare.len >= SPARE_MOST {
            spare.clear();
            known = false;
        }
        for j in guest_turns_n {
            let i = guest_turns[j];
            guest_noted[i] = false;
            let at = guest_at(i);
            if at < 0 && at > NOT_YET { spare.push(Quiet { at: at, i: i }); }
        }
        guest_turns_n = 0;
    }

    fn room() -> bool {
        guard guarded else { return roomy(spare, known, unread, conns.len) { i => quiet_at(i) }; }
        take_turns();
        if now >= rescan_at {
            spare.clear();
            known = false;
            rescan_at = now + guest_look_ms;
            given = ROOM;
        }
        let found = spared(spare, conns.len) { i => guest_at(i) };
        if found { return true; }
        guard !known && look_paid(given, conns.len) else { return false; }
        given = 0;
        guest_looks++;
        return roomy(spare, known, unread, conns.len) { i => guest_at(i) };
    }
    fn kept() -> bool {
        guard guarded else { return spared(spare, conns.len) { i => quiet_at(i) }; }
        take_turns();
        return spared(spare, conns.len) { i => guest_at(i) };
    }

    // Closes quiet connection i for a client accepted past cfg.max_conns,
    // after GOAWAY on h2 and close_notify on TLS, sent at once, as nginx
    // does: a lingering close would keep the slot. Nothing is queued before
    // them. A direct descriptor, which send(2) refuses, sends through the
    // ring, whose send goes out as it's issued, before the close's cancel. A
    // guest that isn't quiet just closes.
    fn give_way(i: i64) {
        given++;
        if quiet_at(i) <= NOT_YET {
            close_conn(i);
            return;
        }
        let c .= conns[i];
        wbuf.clear();
        if c.h2 >= 0 && h2conns[c.h2].started { h2_write_goaway(wbuf, h2conns[c.h2].last_stream, H2_NO_ERROR); }
        if c.tls >= 0 && tls_ready(tls, c.tls) && !tls_seal(tls, c.tls, wbuf, 0, true) { wbuf.clear(); }
        if wbuf.len > 0 && net_send(c.fd, wbuf) < 0 { ring_send(r, c.fd, c.tag, wbuf); }
        wbuf.clear();
        close_conn(i);
    }

    fn close_conn(i: i64) {
        let c .= conns[i];
        // Before CLOSED, whose handler may hang up a socket that a poll
        // would hold open. Only an exchange that waits has one armed, and
        // any of an h2 connection's streams may, for its own key.
        if c.x.stream.waiting { ring_disarm(r, c.x.stream.later.key, SLOT_BITS); }
        if c.h2 >= 0 {
            // Its streams' moves, which no touch took, aren't the next one's.
            streamed = false;
            for k in h2conns[c.h2].streams {
                if h2streams[k].x.stream.waiting { ring_disarm(r, h2streams[k].x.stream.later.key, ~0); }
            }
        }
        abandon(c, H);
        if c.h2 >= 0 {
            h2_release(h2conns[c.h2], h2streams, spill, c.fd, H);
            h2conns.free(c.h2);
            c.h2 = -1;
        }
        // ring_close would drop a close_notify queued now: a connection
        // that ends cleanly queued one before (notify).
        if c.tls >= 0 {
            tls_close(tls, c.tls, c.fd, false);
            c.tls = -1;
        }
        // After every handler call with this connection's Reply: a peer
        // asked for after the close would be kept for the descriptor's next
        // connection (net_conn_peer).
        ring_close(r, c.fd, c.tag, c.reading);
        c.fd = -1;
        if c.x.stream.file >= 0 {
            net_file_close(c.x.stream.file);
            c.x.stream.file = -1;
        }
        c.tag = 0;
        if c.held.len > 0 { spill.free_slice(c.held); }
        if i < file_bytes.len { file_bytes[i] = 0; }
        if i < unacked.len { unacked[i] = -1; }
        if guarded { guest_unmark(i, 0); }
        release_blocked(i);
        conns.free(i);
        open--;
        closed = true;
    }

    fn blocked(c: RingConn<S>&) -> bool { c.queued >= cfg.max_queued }

    fn dynamic_bytes(c: RingConn<S>&, i: i64) -> i64 {
        return c.queued - (if i < file_bytes.len { file_bytes[i] } else { 0 });
    }

    inline fn queue(c: RingConn<S>&, n: i64) {
        c.queued += n;
        guard blocked(c) else { return; }
        let i = (c.tag & 0xFFFFFFFF) as i64;
        let bytes = dynamic_bytes(c, i);
        if bytes >= cfg.max_queued && bytes - n < cfg.max_queued {
            let victim = charge_blocked(i);
            if victim >= 0 { shed_for(i, victim); }
        }
    }

    // Sheds victim, and those after it, for the charge of connection i's
    // blocked socket. Apart from queue, which every response goes through.
    fn shed_for(i: i64, first: i64) {
        var victim = first;
        while victim >= 0 {
            // What h2 streams hold is this worker's memory, which the next
            // connection's may take the place of in this pass.
            if victim != i && charges[victim].bytes > 0 { shed_now(victim); }
            else {
                release_blocked(victim);
                shedding.push(conns[victim].tag);
                // i's own bytes stay charged until it closes.
                if victim == i { break; }
            }
            victim = charge_over();
        }
    }

    // Resets and closes a selected connection, unless it
    // closed since: the reset frees its socket's queues at once, where a
    // close would keep them until the client took what they hold, or the
    // kernel gave up on it. A direct descriptor gets the ordinary close.
    fn shed(tag: u64) {
        let i = (tag & 0xFFFFFFFF) as i64;
        guard i < conns.len && conns[i].tag == tag else { return; }
        net_reset(conns[i].fd);
        close_conn(i);
    }

    // shed, at once, for connection i, which isn't the one the loop drives:
    // a completion that comes for it later finds its tag gone.
    fn shed_now(i: i64) {
        // close_conn clears it for a connection that no touch follows.
        let moved = streamed;
        shed(conns[i].tag);
        streamed = moved;
    }

    // Room in the worker's budget for n bytes more that h2 connection i, which
    // pump_h2 drives, is to hold for its streams (h2_answer). False where i is
    // to go, which pump_h2 then sheds.
    fn room_for(i: i64, n: i64) -> bool {
        guard charge_held(i, n, shed_now) else { return false; }
        guard h3_serves(tls) && !fit_h3(i) else { return true; }
        release_held(i, n);
        return false;
    }

    // Ends connections until HTTP/3's and those charged fit the share
    // together (h3_make_room). False where it's driven, the one pump_h2
    // drives, or -1, that is to go. That one has just moved.
    fn fit_h3(driven: i64) -> bool {
        while h3_over(tls) {
            let i, at, marked = charge_stillest() {
                if it == driven { now } else { conns[it].deadline - (if conns[it].h2 >= 0 { cfg.idle_ms } else { cfg.write_ms }) }
            };
            guard h3_make_room(tls, at, now, marked, H) else { break; }
            if i == driven { return false; }
            shed_now(i);
        }
        return true;
    }

    // Queues wbuf to send, behind the connection's sends before it. On a TLS
    // connection, it queues sealed instead: what OpenSSL has waiting to send,
    // then wbuf sealed, and close_notify once the connection is CLOSING,
    // unless its response was cut or is unfinished (notifies). If
    // OpenSSL fails, the connection sends nothing more, and the sweep closes
    // it.
    fn flush(c: RingConn<S>&) {
        if c.tls >= 0 {
            guard seal(c) && sealed.len > 0 else { return; }
            let e = ring_send(r, c.fd, c.tag, sealed);
            guard e >= 0 else { return Error { call: "send", code: -e } from spin; }
            if e != 1 { queue(c, sealed.len); }
            sealed.clear();
            return;
        }
        let deferred = shared_pending();
        guard wbuf.len + deferred > 0 else { return; }
        let e = if deferred > 0 { ring_send_shared(r, c.fd, c.tag, wbuf) } else { ring_send(r, c.fd, c.tag, wbuf) };
        if deferred > 0 { shared_taken(); }
        guard e >= 0 else { return Error { call: "send", code: -e } from spin; }
        if e != 1 { queue(c, wbuf.len + deferred); }
        wbuf.clear();
    }

    // flush, for a pass of an h2 burst on c, which has nothing queued: the
    // socket takes it at any size, with MSG_MORE while more of the burst
    // follows. With nothing to send and no more, it pushes what the last
    // pass held back. Returns whether the pass went whole.
    fn flush_pass(c: RingConn<S>&, more: bool) -> bool {
        if c.tls >= 0 { guard seal(c) else { return false; } }
        let out: const u8[:] = if c.tls >= 0 { sealed } else { wbuf };
        guard out.len > 0 || !more else { return true; }
        let e = ring_send_pass(r, c.fd, c.tag, out, more);
        guard e >= 0 else { return Error { call: "send", code: -e } from spin; }
        if e != 1 { queue(c, out.len); }
        sealed.clear();
        wbuf.clear();
        return e == 1;
    }

    // Seals wbuf after what sealed holds, for TLS connection c. If OpenSSL
    // fails, c sends nothing more, and the sweep closes it.
    fn seal(c: RingConn<S>&) -> bool {
        let ok = tls_seal_to(tls, c.tls, wbuf, sealed, c.state == CLOSING && notifies(c.x));
        wbuf.clear();
        if !ok {
            sealed.clear();
            c.state = DRAINING;
            c.deadline = now;
        }
        return ok;
    }

    // Shuts down c's side once what it queued has gone, after a refusal or
    // an h2c GOAWAY, and gives the client cfg.linger_ms to close.
    fn drain(c: RingConn<S>&) {
        guard c.queued == 0 && c.state == CLOSING else { return; }
        net_shutdown(c.fd, SHUT_WR);
        c.state = DRAINING;
        c.deadline = now + cfg.linger_ms;
        let thrown_before = c.x.taken;
        c.x.taken = 0;
        // A dropped body's pause ends: the linger reads, as it does after a
        // plain client's FIN, which left no receive posted, and what's left of
        // max_drain besides, which a response sent at once left unread. With a
        // cancel still in flight, its last completion parks the receive, and
        // rearm posts it.
        if c.x.body == BodyReader.Discard {
            c.x.taken = min(thrown_before - cfg.max_drain, 0);
            c.stalled = false;
            if !c.reading {
                ring_recv(r, c.fd, c.tag);
                c.reading = true;
            }
        }
    }

    // Closes an OPEN connection as a refusal does, after what wbuf holds:
    // over TLS, close_notify follows once its handshake is done, or a failed
    // handshake's alert.
    fn notify(c: RingConn<S>&) {
        c.state = CLOSING;
        c.deadline = now + cfg.linger_ms;
        let had = c.queued;
        flush(c);
        if c.h2 >= 0 { h2_queued(c, h2conns[c.h2], h2streams, had, c.queued); }
        drain(c);
    }

    // Queues wbuf and then the file send_file gave the exchange
    // (Stream.direct), which the ring then owns.
    fn send_file(c: RingConn<S>&) {
        flush(c);
        let s .= c.x.stream;
        let e = ring_send_file(r, c.fd, c.tag, s.file, s.file_off, s.file_left);
        s.file = -1;
        guard e >= 0 else { return Error { call: "send", code: -e } from spin; }
        let i = (c.tag & 0xFFFFFFFF) as i64;
        if i >= file_bytes.len { file_bytes.resize(i + 1, 0); }
        file_bytes[i] += s.file_left;
        c.queued += s.file_left;
        s.file_left = 0;
    }

    // Holds n received bytes from off on, those of provided buffer buf or of
    // src, after rbuf[..rlen].
    fn hold(c: RingConn<S>&, buf: i32, src: const u8[:], off: i64, n: i64) {
        guard rlen + n - off > 0 else { return; }
        // The held input replay answers is src, all of c.held, and rbuf's
        // rest came from just before off: it goes back there, and the run
        // stays where it is, so that a request answered from it copies about
        // rbuf's bytes, not all that's held.
        if replaying {
            let b = off - rlen;
            c.held[b..off].move_from(rbuf[..rlen]);
            if b > 0 { spill.free_slice(c.held[..b]); }
            c.held = c.held[b..];
            replaying = false;
            rlen = 0;
            return;
        }
        c.held = spill.alloc_slice(rlen + n - off);
        c.held[..rlen].move_from(rbuf[..rlen]);
        if buf >= 0 { ring_take(r, buf, off, c.held[rlen..]); }
        else { copy_from(c.held[rlen..], src[off..n]); }
        rlen = 0;
    }

    // Answers n received bytes after rbuf[..rlen]: those of provided buffer
    // buf, or of src when buf is -1. rbuf takes them as it has room. If the
    // connection reaches cfg.max_queued, it stops reading and holds the rest;
    // while its exchange waits, unless upgraded (holds_input), it holds the
    // rest, and stops reading once it holds rbuf's worth. wake goes to answer
    // first (answer).
    fn pump(c: RingConn<S>&, buf: i32, src: const u8[:], n: i64, wake: const Event&) {
        // answer's DISCARDED: once a dropped body has used up max_drain, c
        // reads no more; while c is blocked, what arrives is thrown away
        // without MORE, which comes once the queue falls below max_queued
        // (sent).
        fn discarded(used: bool) -> bool {
            if used { thrown(c, 0); }
            return !blocked(c);
        }
        // At least once, with no bytes, to go on with a response.
        var off: i64 = 0;
        var ev = wake;
        loop {
            let k = min(n - off, rbuf.len - rlen);
            if buf >= 0 { ring_take(r, buf, off, rbuf[rlen..rlen + k]); }
            else { copy_from(rbuf[rlen..rlen + k], src[off..off + k]); }
            rlen += k;
            off += k;
            let rest, done, full = answer(c, rbuf, rlen, wbuf, common, cfg, fresh, stopping, now, ev, H, discarded) {
                flush(c);
                !blocked(c)
            };
            ev.kind = NO_EVENT;
            rlen = rest;
            if done > 0 { progress = true; }
            // The ring sends the file in order, so answering goes on.
            if c.x.stream.file >= 0 {
                send_file(c);
                if c.state == OPEN && !blocked(c) && !holds_input(&c.x) { continue; }
            }
            if c.state != OPEN {
                // h2's preface (answer): feed hands what arrived to pump_h2.
                if c.state == PREFACE {
                    hold(c, buf, src, off, n);
                    return;
                }
                rlen = 0;
                if c.x.body == BodyReader.Discard { thrown(c, n - off); }
                // A close with nothing more to send, as at a WAKE that ends a
                // response cut short, or with a send the socket took at once,
                // has no send left to complete and drain it (sent). It may
                // have ended a wait, whose timer another can have now. A
                // plain connection's last response goes out inside the call
                // where the socket takes it, so the shutdown follows at once,
                // as serve_epoll's does: one a pass later finds the client
                // closed first, which then holds the TIME_WAIT, and its
                // connects slow as those fill its ports. On IOCP's ring and
                // a direct descriptor (Config.ring_direct), the pass reports
                // the send only through its completion, so the shutdown
                // waits for that.
                if c.tls < 0 && c.queued == 0 && wbuf.len > 0 && shared_pending() == 0 {
                    let e = ring_send_pass(r, c.fd, c.tag, wbuf, false);
                    guard e >= 0 else { return Error { call: "send", code: -e } from spin; }
                    if e != 1 { queue(c, wbuf.len); }
                    wbuf.clear();
                } else {
                    flush(c);
                }
                drain(c);
                drop_timer(c.x.stream);
                return;
            }
            // A dropped body's bytes go on to answer, which throws them away.
            if (blocked(c) || holds_input(&c.x)) && c.x.body != BodyReader.Discard {
                hold(c, buf, src, off, n);
                // A replay that's still on held nothing: replay frees the run.
                if blocked(c) || c.held.len >= rbuf.len && !replaying {
                    c.stalled = true;
                    if c.reading { ring_cancel(r, c.tag); }
                }
                break;
            }
            if off >= n { break; }
        }
        if rlen > 0 && replaying { hold(c, buf, src, off, n); }
        else if rlen > 0 {
            c.held = spill.alloc_slice(rlen);
            c.held.move_from(rbuf[..rlen]);
        }
        flush(c);
    }

    // pump for an h2c connection: the h2 driver takes every byte but a
    // frame's incomplete start, which c holds, and its frames are sent in
    // passes of about h2_pass, a TLS connection's sealed every H2_SEAL
    // bytes on the way. It goes on while the socket takes each pass whole
    // (flush_pass), up to H2_TURN, and then after the pass's other work
    // (again). Once the connection reaches cfg.max_queued, it holds the rest
    // until a send completes, and reads on until it holds rbuf's worth: a new
    // request, a reset or credit then comes before more of a long response.
    // wake is for stream wake_at (h2_answer).
    fn pump_h2(c: RingConn<S>&, buf: i32, src: const u8[:], n: i64, wake: const Event&) {
        let slot = (c.tag & 0xFFFFFFFF) as i64;
        var off: i64 = 0;
        var ev = wake;
        // The last pass went whole with MSG_MORE: the next goes out the same
        // way at any size. The pump ends after one without it, or with the
        // connection, whose shutdown or close pushes what it held back.
        var corked = false;
        // The passes that went whole.
        var gone = 0;
        loop {
            let k = min(n - off, rbuf.len - rlen);
            if buf >= 0 { ring_take(r, buf, off, rbuf[rlen..rlen + k]); }
            else { copy_from(rbuf[rlen..rlen + k], src[off..off + k]); }
            rlen += k;
            off += k;
            if c.state != OPEN {
                rlen = 0;
                break;
            }
            // A connection with sends waiting gets what cfg.max_queued leaves.
            let pass = if c.queued > 0 { cfg.max_queued } else { h2_pass };
            let room = max(pass - c.queued - sealed.len, 0);
            let limit = if c.tls >= 0 { min(room, H2_SEAL) } else { room };
            let rest, full, moved = h2_answer(c, slot, h2conns[c.h2], h2streams, spill, rbuf, rlen, wbuf,
                                              limit, limit, max(H2_UNSENT - c.queued - sealed.len, 0), h2out, h2fields,
                                              h2pseudo, h2cookie, h2huff, h2fb, common, cfg, h2blank, stopping, now,
                                              ev, wake_at, H, room_for);
            ev.kind = NO_EVENT;
            // The budget had no room for what c would hold (room_for): its
            // streams have ended, nothing more goes, and the pass's end
            // resets it.
            if c.state == DRAINING {
                rlen = 0;
                wbuf.clear();
                sealed.clear();
                release_blocked(slot);
                shedding.push(c.tag);
                break;
            }
            if moved { streamed = true; }
            rlen = rest;
            // A TLS piece is sealed at once, and sent once the pass is whole.
            if full && c.tls >= 0 && c.state == OPEN {
                guard seal(c) else {
                    rlen = 0;
                    break;
                }
                if c.queued + sealed.len < pass { continue; }
            }
            let had = c.queued;
            var over = false;
            if had == 0 && (full || corked) {
                // A turn's last pass isn't corked: the next may never come.
                gone += pass;
                let last = gone >= H2_TURN && off >= n;
                let whole = flush_pass(c, full && !last) && full;
                corked = whole && !last;
                over = whole && last;
            } else {
                flush(c);
                corked = false;
            }
            if h2_queued(c, h2conns[c.h2], h2streams, had, c.queued) { streamed = true; }
            if c.state != OPEN {
                rlen = 0;
                break;
            }
            // The socket took what wbuf held: the rest is answered now.
            if over {
                let h .= h2conns[c.h2];
                if !h.again { again.push(c.tag); }
                h.again = true;
                break;
            }
            if full && !blocked(c) { continue; }
            if full || blocked(c) {
                hold(c, buf, src, off, n);
                c.stalled = true;
                if c.reading && c.held.len >= rbuf.len { ring_cancel(r, c.tag); }
                break;
            }
            if off >= n { break; }
        }
        if rlen > 0 && replaying { hold(c, buf, src, off, n); }
        else if rlen > 0 {
            c.held = spill.alloc_slice(rlen);
            c.held.move_from(rbuf[..rlen]);
        }
        drain(c);
    }

    // Shared ranges go out from their blobs only on a plain socket, and only
    // while handlers answer here: pump flushes them all before it returns.
    fn feed(c: RingConn<S>&, buf: i32, src: const u8[:], n: i64, wake: const Event&) {
        if c.h2 >= 0 { pump_h2(c, buf, src, n, wake); return; }
        shared_gather(c.tls < 0);
        pump(c, buf, src, n, wake);
        shared_gather(false);
        if c.state == PREFACE {
            // h2c by prior knowledge: the connection's h2 state, as accept
            // allocates it on an h2c listener, and what pump held, preface
            // first, to the h2 driver.
            c.state = OPEN;
            c.h2 = h2conns.alloc_index(h2_conn(cfg, now)) as i32;
            let held = c.held;
            c.held = c.held[..0];
            pump_h2(c, -1, held, held.len, none);
            spill.free_slice(held);
        }
    }

    // Answers what c holds, after ev, which goes to answer first. c.held
    // stays the run it answers from until hold keeps what's left of it,
    // or else this frees it.
    fn replay(c: RingConn<S>&, ev: const Event&) {
        replaying = c.held.len > 0;
        rlen = 0;
        feed(c, -1, c.held, c.held.len, ev);
        if replaying {
            spill.free_slice(c.held);
            c.held = c.held[..0];
            replaying = false;
        }
    }

    // Closes TLS connection c once it has answered what it held, if its
    // client's close_notify came behind them (received): OpenSSL reports it
    // again. One of them that waits then ends with CLOSED, as at a
    // close_notify during a wait.
    fn ended(c: RingConn<S>&) {
        guard c.tls >= 0 && c.h2 < 0 && c.state == OPEN && (!c.stalled || c.x.stream.waiting) else { return; }
        plain.clear();
        if !tls_take(tls, c.tls, "", plain) { notify(c); }
    }

    // Goes on with c's exchange, which waited, with ev, its WAKE or TIMEOUT,
    // and then with what c holds.
    fn resume(c: RingConn<S>&, ev: const Event&) {
        // The wait is over: a socket still armed for it would wake the
        // exchange's next one with SOCKET_READY. Once, here: a call in each
        // of delivered's and timed_out's paths cost the request path 2 user
        // instructions (bench/count.sh), though none of them runs there.
        if ev.kind != NO_EVENT && ev.kind != DRAINED {
            ring_disarm(r, if wake_at >= 0 { h2streams[wake_at].x.stream.later.key } else { c.x.stream.later.key }, ~0);
        }
        progress = false;
        if c.x.body != BodyReader.Discard { c.stalled = false; }
        // The handler's call isn't progress while a send is unfinished, or a
        // handler that pauses its response would keep a client that doesn't
        // read: only its sends are (sent).
        let stuck = c.queued > 0;
        replay(c, ev);
        if stuck { progress = false; }
        if c.state != DRAINING && !c.reading && !c.stalled {
            ring_recv(r, c.fd, c.tag);
            c.reading = true;
        }
        touch(c);
    }

    // A message to key, for the exchange that waits for it, if any, or for
    // the worker.
    fn delivered(key: u64, tag: i32, bytes: const u8[:]) {
        if key == worker_key(cfg) {
            call_worker(fresh, WORKER, tag, bytes, open + h3_count(tls), H);
            return;
        }
        let k = h2_key_index(cfg.max_conns, key);
        if k >= 0 {
            if h3_serves(tls) && h3_delivered(tls, key, tag, bytes, common, now, H) { return; }
            guard k < h2streams.len && h2_waits_for(h2streams[k], key) else { return; }
            let s .= conns[h2streams[k].slot];
            guard s.fd >= 0 && s.state == OPEN else { return; }
            // The wait's timer stays booked through the call, for wait_on;
            // retire gives it back unless the handler waits again.
            let kind = mail_kind(h2streams[k].x.stream, key);
            h2streams[k].x.stream.waiting = false;
            wake_at = k;
            let ev = Event { kind: kind, req: nothing, data: bytes, whole: false, trailers: "", tag: tag };
            resume(s, ev);
            wake_at = -1;
            return;
        }
        let i = later_slot(key);
        guard i < conns.len else { return; }
        let c .= conns[i];
        guard waits_for(c, key) else { return; }
        let kind = mail_kind(c.x.stream, key);
        c.x.stream.waiting = false;
        let ev = Event { kind: kind, req: nothing, data: bytes, whole: false, trailers: "", tag: tag };
        resume(c, ev);
    }

    // The exchange of key, which waited, is owed TIMEOUT, unless a WAKE
    // ended its wait first. Its timer has fired, whether or not it's owed:
    // the handle goes (drop_timer).
    fn timed_out(key: u64) {
        let k = h2_key_index(cfg.max_conns, key);
        if k >= 0 {
            if h3_serves(tls) && h3_timed_out(tls, key, common, now, H) { return; }
            guard k < h2streams.len else { return; }
            let st .= h2streams[k];
            guard st.id > 0 && st.x.stream.later.key == key else { return; }
            st.x.stream.timer = Handle { .. };
            let s .= conns[st.slot];
            guard st.x.stream.waiting && s.fd >= 0 && s.state == OPEN else { return; }
            st.x.stream.waiting = false;
            retire(st.x.stream);
            wake_at = k;
            let ev = Event { kind: TIMEOUT, req: nothing, data: "", whole: false, trailers: "" };
            resume(s, ev);
            wake_at = -1;
            return;
        }
        let i = later_slot(key);
        guard i < conns.len else { return; }
        let c .= conns[i];
        guard c.fd >= 0 && c.x.stream.later.key == key else { return; }
        c.x.stream.timer = Handle { .. };
        guard c.state == OPEN && c.h2 < 0 && c.x.stream.waiting else { return; }
        c.x.stream.waiting = false;
        // An upgraded exchange's TIMEOUT is a tick that ends nothing: its key stays live through the
        // handler, as through WAKE, so a publisher's mail_live finds it; answer retires it after. A
        // reply it waited for is too late from here.
        if raw(c.x.stream) { forget_reply(c.x.stream); } else { retire(c.x.stream); }
        let ev = Event { kind: TIMEOUT, req: nothing, data: "", whole: false, trailers: "" };
        resume(c, ev);
    }

    // Counts n bytes of c's dropped body that came after answer could take
    // them, the receive's completions already made as it was cancelled, or
    // as the connection closes, and stops reading at max_drain.
    fn thrown(c: RingConn<S>&, n: i64) {
        c.x.taken += n;
        if c.x.taken >= cfg.max_drain && !c.stalled {
            c.stalled = true;
            if c.reading { ring_cancel(r, c.tag); }
        }
    }

    // Takes n received bytes, those of provided buffer buf or of src when
    // buf is -1: answers them, or holds them while the connection can't.
    fn take(c: RingConn<S>&, buf: i32, src: const u8[:], n: i64) {
        // A connection that isn't OPEN drops what arrives.
        if c.state != OPEN {
            if c.x.body == BodyReader.Discard { thrown(c, n); }
        } else if c.stalled || holds_input(&c.x) {
            // Only a pause stalls a dropped body (pump), which arrives late.
            if c.x.body == BodyReader.Discard {
                thrown(c, n);
                return;
            }
            let m = c.held.len;
            if m == 0 { c.x.since = now; }
            c.held = if m == 0 { spill.alloc_slice(n) } else { spill.realloc_slice(c.held, m + n) };
            if buf >= 0 { ring_take(r, buf, 0, c.held[m..]); }
            else { copy_from(c.held[m..], src[..n]); }
            // A blocked h2 connection reads on to here (pump_h2).
            if c.held.len >= rbuf.len && (!c.stalled || c.h2 >= 0 && m < rbuf.len) {
                c.stalled = true;
                if c.reading { ring_cancel(r, c.tag); }
            }
        } else {
            rlen = c.held.len;
            if rlen == 0 { c.x.since = now; }
            if rlen > 0 {
                rbuf[..rlen].move_from(c.held);
                spill.free_slice(c.held);
                c.held = c.held[..0];
            }
            feed(c, buf, src, n, none);
        }
    }

    // A receive's completion. False when the connection is done.
    fn received(c: RingConn<S>&, cq: Completion) -> bool {
        if !cq.more { c.reading = false; }
        if cq.res > 0 && c.tls >= 0 && c.state == OPEN {
            // The records' plaintext is answered, and then what OpenSSL has
            // to send goes out: the handshake's flights, or an alert. A
            // client's close_notify, or a failed handshake, closes the
            // connection after them.
            wire.resize(cq.res as i64, 0);
            ring_take(r, cq.buf, 0, wire);
            ring_give(r, cq.buf);
            plain.clear();
            let full = blocked(c);
            let before = c.queued;
            let going = tls_take(tls, c.tls, wire, plain);
            if plain.len > 0 {
                // The first plaintext: if ALPN chose h2, feed gives its
                // preface to pump_h2.
                if c.h2 == -1 {
                    c.h2 = if tls_h2(tls, c.tls) { h2conns.alloc_index(h2_conn(cfg, now)) as i32 } else { -2 };
                }
                take(c, -1, plain, plain.len);
            }
            // A close_notify behind requests held for a send's completion
            // closes after their responses (ended), as a plain client's FIN
            // does, and nginx's close_notify. Behind a wait, it's the client
            // gone, as a FIN is.
            let later = c.h2 < 0 && c.stalled && c.held.len > 0 && !c.x.stream.waiting;
            if !going && c.state == OPEN && !later { notify(c); } else {
                let had = c.queued;
                flush(c);
                if c.h2 >= 0 && h2_queued(c, h2conns[c.h2], h2streams, had, c.queued) { streamed = true; }
                // TLS answers records that carry no plaintext, which pump
                // never sees: libssl's server each KeyUpdate. Past max_queued
                // c stops reading, as pump has it, an h2 connection that
                // reads on (pump_h2) too, and a dropped body's answers count
                // as its bytes, up to max_drain.
                if full && c.x.body == BodyReader.Discard { thrown(c, c.queued - before); }
                else if blocked(c) && c.state == OPEN && (!c.stalled || c.h2 >= 0 && c.reading && c.queued > had) && c.x.body != BodyReader.Discard {
                    c.stalled = true;
                    if c.reading { ring_cancel(r, c.tag); }
                }
            }
        } else if cq.res > 0 && c.state == DRAINING {
            ring_give(r, cq.buf);
            c.x.taken += cq.res as i64;
            guard c.x.taken <= LINGER_BYTES else { return false; }
        } else if cq.res > 0 {
            take(c, cq.buf, "", cq.res as i64);
            ring_give(r, cq.buf);
        } else if cq.res == 0 && c.queued > 0 && c.tls < 0 && c.h2 < 0 && c.x.body == BodyReader.None &&
                  !c.x.stream.waiting {
            // A plain HTTP/1.x client shut its side after its requests, as
            // OpenBSD's nc -N and some proxies do: their responses, whole or
            // sent at MORE as the socket takes them, still go. The receive
            // that a send's completion queues (sent) ends at once, and closes
            // the connection once nothing is queued. A response that waits
            // (later, wait_socket), an upgraded connection (body Raw), a body
            // still to come, and TLS take EOF as the client gone, below.
            return true;
        } else if cq.res == 0 && c.x.body == BodyReader.Discard && c.tls < 0 && c.state != DRAINING {
            // So does one that shuts its side after a dropped body
            // (drop_input), the response waiting or not: the next receive
            // comes from a send's completion or a wake, and ends at once.
            return true;
        } else if cq.res == 0 && c.h2 >= 0 && c.tls < 0 && c.state == OPEN && (c.queued > 0 || h2conns[c.h2].again) {
            // An h2c client that shut its side gets what the socket alone
            // holds back: a receive queued later ends at once, and closes the
            // connection once nothing is queued.
            return true;
        } else if cq.res == 0 || (cq.res != -ENOBUFS && cq.res != -ECANCELED) {
            return false;   // the client closed or reset
        }
        if !c.reading && !c.stalled { parked.push(c.tag); }
        return true;
    }

    // Queues the parked connections' receives again, oldest first, while
    // their rings have a provided buffer free for each. Queued again at once
    // after ENOBUFS, a receive fails again at once while more connections
    // have bytes than the ring has buffers, and the failures fill each pass.
    fn rearm() {
        while parked_at < parked.len {
            let tag = parked[parked_at];
            let i = (tag & 0xFFFFFFFF) as i64;
            if i < conns.len && conns[i].tag == tag && !conns[i].reading && !conns[i].stalled {
                if !ring_recv_spare(r, conns[i].fd, tag) { break; }
                conns[i].reading = true;
            }
            parked_at++;
        }
        if parked_at > 0 && parked_at * 2 >= parked.len {
            drop_first(parked, parked_at);
            parked_at = 0;
        }
    }

    // A send's completion, or a part's, whose res is 0: progress, while the
    // bytes stay queued. False when the connection is done.
    inline fn sent(c: RingConn<S>&, res: i32, file: bool) -> bool {
        guard res >= 0 else { return false; }   // EPIPE, ECONNRESET: the client left
        let i = (c.tag & 0xFFFFFFFF) as i64;
        // Whether the queue was at max_queued, which held back a dropped
        // body's MORE (pump).
        var was = false;
        var on = false;
        if file {
            file_bytes[i] -= res as i64;
            was = blocked(c);
        } else if blocked(c) {
            was = true;
            let bytes = dynamic_bytes(c, i);
            if bytes >= cfg.max_queued && bytes - res as i64 < cfg.max_queued { release_blocked(i); }
        }
        c.queued -= res as i64;
        if c.queued > 0 { refilled(c, i); }
        if guarded && c.queued == 0 { guest_turn(i); }
        progress = true;
        drain(c);
        if was && !blocked(c) && c.x.body == BodyReader.Discard && c.state == OPEN && c.x.stream.open &&
           !c.x.stream.waiting {
            rlen = 0;
            feed(c, -1, "", 0, none);
        }
        // open first: it's false once a response is whole, which spares most
        // completions the enum comparison, a call where gcc doesn't inline it.
        if c.x.stream.open && c.x.stream.framing == Framing.RawDrain && c.queued == 0 && c.state == OPEN {
            c.x.stream.framing = Framing.Raw;
            let ev = Event { kind: DRAINED, req: nothing, data: "", whole: false, trailers: "" };
            resume(c, ev);
        }
        // A dropped body's stall is its pause, which lasts until the linger,
        // and a wait's with rbuf's worth held lasts until it ends (resume).
        // A closing connection reads for its linger, and answers nothing
        // more.
        if c.stalled && !blocked(c) && c.x.body != BodyReader.Discard && (c.state != OPEN || c.held.len < rbuf.len || !holds_input(&c.x)) {
            c.stalled = false;
            if c.state == OPEN {
                replay(c, none);
                ended(c);
                // Blocked again, h2 reads on (pump_h2): only here, so that
                // what TLS answers without plaintext waits for the socket.
                on = c.h2 >= 0 && c.state == OPEN && c.held.len < rbuf.len;
            }
        }
        if !c.reading && (!c.stalled || on) {
            ring_recv(r, c.fd, c.tag);
            c.reading = true;
        }
        return true;
    }

    // Moves the deadline of a connection after a completion. Progress
    // restarts the clock; the first bytes of a request after an idle spell
    // shorten it.
    fn touch(c: RingConn<S>&) {
        // An h2 connection's deadline is idle_ms from a stream's last move
        // (h2_answer): PINGs and other control frames, which cost a client
        // nothing, don't keep a stalled stream. While a response's frames
        // wait for the socket, it's from when the socket last took some
        // (h2_moves): progress is the sends' alone here (sent). A stream that
        // waits with nothing unsent has later's limit instead (sweep).
        if c.h2 >= 0 {
            let moves = h2_moves(h2conns[c.h2], c.queued, progress, streamed);
            streamed = false;
            if moves && c.state != DRAINING { c.deadline = now + cfg.idle_ms; }
            return;
        }
        guard c.state != DRAINING else { return; }
        // A handshake has request_ms from the accept, however it progresses.
        guard c.tls < 0 || tls_ready(tls, c.tls) else { return; }
        let sending = c.queued > 0;
        let idle = idle(c) && !sending;
        if progress { c.deadline = now + (if idle { cfg.idle_ms } else { busy_ms(c, sending, cfg) }); }
        else if !idle { c.deadline = min(c.deadline, now + busy_ms(c, sending, cfg)); }
    }

    // Closes the connections past their deadline. One still waiting for the
    // rest of a request is refused with a 408 instead, which closes it as
    // any refusal does; cfg.linger_ms bounds the send. A close aborts a send in
    // flight on Windows, and io_uring's cancels one that hasn't gone out.
    // An exchange that waits with nothing unsent has its own time limit
    // instead. An h2 connection kept open has its stalled streams reset
    // (stalls).
    fn sweep() {
        for i in conns.len {
            let c .= conns[i];
            if c.fd < 0 { continue; }
            acked(c, i);
            if c.deadline > now || (c.x.stream.waiting && c.queued == 0 && c.state == OPEN) {
                if c.h2 >= 0 { stalls(c); }
                continue;
            }
            if c.h2 >= 0 {
                let h .= h2conns[c.h2];
                if c.state == OPEN && c.queued == 0 {
                    if h2_waits(h, h2streams) {
                        stalls(c);
                        continue;
                    }
                    // An idle one is sent GOAWAY (RFC 9113 §9.1).
                    if h.streams.len == 0 {
                        wbuf.clear();
                        h2_write_goaway(wbuf, h.last_stream, H2_NO_ERROR);
                        h.goaway = true;
                        notify(c);
                        continue;
                    }
                }
                close_conn(i);
                continue;
            }
            // A handshake that didn't finish in time gets no 408.
            let shaken = c.tls < 0 || tls_ready(tls, c.tls);
            if owes_408(c, c.queued > 0) && shaken {
                wbuf.clear();
                refuse(wbuf, 408, common);
                refused(c.x, 408);
                // CLOSING first, for TLS's close_notify after the 408.
                c.state = CLOSING;
                c.deadline = now + cfg.linger_ms;
                flush(c);
                drain(c);
                continue;
            }
            // An idle TLS connection is sent close_notify, as at a stop.
            if c.tls >= 0 && shaken && c.state == OPEN && idle(c) && c.queued == 0 {
                notify(c);
                continue;
            }
            close_conn(i);
        }
        known = false;
    }

    // Restarts write_ms for connection c, in slot i, whose sends wait for
    // its socket, once its client has acknowledged ACK_STEP bytes since
    // (acked_step). Linux completes a send that waits only once about a
    // third of the send buffer is free, which a slow reader of a large
    // buffer, taking bytes all along, can take longer than write_ms to free.
    // max keeps a longer deadline, such as a refusal's linger_ms, that the
    // next completion would replace anyway.
    fn acked(c: RingConn<S>&, i: i64) {
        let q = if sampled(c, c.queued > 0) && (c.tls < 0 || tls_ready(tls, c.tls)) { net_unacked(c.fd) } else { -1 };
        guard q >= 0 || i < unacked.len else { return; }
        if i >= unacked.len { unacked.resize(i + 1, -1); }
        let base, moved = acked_step(unacked[i], q);
        if moved { c.deadline = max(c.deadline, now + cfg.write_ms); }
        unacked[i] = base;
    }

    // The socket of connection c, in slot i, took more while sends wait: a
    // baseline the sweep has for it rises with what the socket holds now. The
    // next sweep would take the higher count as the baseline, and miss what
    // the client acknowledged since the send.
    fn refilled(c: RingConn<S>&, i: i64) {
        guard i < unacked.len && unacked[i] > 0 else { return; }
        unacked[i] = max(unacked[i], net_unacked(c.fd));
    }

    // Resets the streams of h2 connection c, which its deadline keeps, that
    // flow control has stalled for write_ms (h2_stalled): a resume, as
    // begin_stop's, reaches h2_answer, which resets them. Not while c's
    // sends hold its input (stalled): the resume would answer a held request
    // behind them. That time doesn't count.
    fn stalls(c: RingConn<S>&) {
        let unseen = if c.stalled { now - next_sweep + 1000 } else { 0 };
        guard c.state == OPEN && h2_stalled(h2conns[c.h2], h2streams, now, cfg.write_ms, unseen) else { return; }
        h2conns[c.h2].expire = true;
        resume(c, none);
    }

    // Closes the listeners and the connections between requests, and gives
    // the rest cfg.grace_ms to finish. A listener's accept holds it open
    // until the accept is cancelled: in a process a signal kills, until the
    // kernel tears the ring down, after the exit (docs/known-issues.md).
    fn begin_stop() {
        stopping = true;
        stop_by = now + cfg.grace_ms;
        stop_accepting();
        close_own();
        for k in lfds.len { lfds[k] = -1; }
        for h in held[held_at..] { net_close(h.fd); }
        held.clear();
        held_at = 0;
        if h3_serves(tls) { h3_stop(tls, now); }
        for i in conns.len {
            let c .= conns[i];
            // An h2c connection sends GOAWAY, and closes once its streams end.
            if c.fd >= 0 && c.h2 >= 0 { if c.state == OPEN { resume(c, none); } }
            else if c.fd >= 0 && c.state == OPEN && idle(c) && c.queued == 0 {
                // A TLS connection is sent close_notify, and closes once the
                // client does, or at the sweep.
                if c.tls >= 0 && tls_ready(tls, c.tls) { notify(c); } else { close_conn(i); }
            }
            else if c.fd >= 0 && c.x.stream.waiting { c.x.keep_alive = false; }
        }
    }

    // The loop, until a call fails or a stop ends it: then the error, or one
    // with code 0, is returned from here.
    fn spin() -> Error {
        loop {
            // A wait ends within a second, for the sweep and a stopped
            // accept's retry, or at the next timer; the waker ends it for
            // mail and a stop.
            var timeout = if woken_n > 0 || again.len > 0 { 0 } else { wait_for(wait_timers) };
            if h3_serves(tls) { timeout = min(timeout, h3_wait(tls, now, 1000) as i64 * 1000); }
            // Clients wait for a connection to fall quiet, or a guest's time to
            // end.
            if held.len > 0 || guarded && open >= cfg.max_conns && !kept() { timeout = min(timeout, 10000); }
            let n = ring_wait(r, done, timeout as i32, cfg.ring_batch_us);
            if n == -EINTR { continue; }
            guard n >= 0 else { return Error { call: "wait", code: -n }; }
            file_pass();
            if unread {
                known = false;
                unread = false;
            }
            now = net_clock_ms();
            let t = net_time_s();
            if t != date_s {
                common.clear();
                common_fields(common, cfg.server, t);
                date_s = t;
            }
            closed = false;
            let due = again.len;
            for cq in done[..n] {
                if cq.tag == RING_LISTENER || (cq.tag < RING_WAKE && cq.tag >= RING_WAKE - MAX_LISTENERS) {
                    let k: i64 = if cq.tag == RING_LISTENER { 0 } else { (RING_WAKE - cq.tag) as i64 };
                    if k < lfds.len { accepted(k, cq); }
                    continue;
                }
                if cq.tag == RING_WAKE {
                    // A worker's mail asks its wakes now, as mail did, not after the pass's other events.
                    if waiting { mail_take(box) { key, tag, bytes => delivered(key, tag, bytes); }; wake_all() { key, tag => delivered(key, tag, ""); }; }
                    continue;
                }
                let i = (cq.tag & 0xFFFFFFFF) as i64;
                if i >= conns.len || conns[i].tag != cq.tag {
                    // An outbound socket that wait_socket armed, here off
                    // the connections' path.
                    if cq.tag == RING_SOCKET {
                        let key = ring_socket(r, cq.buf);
                        if h3_serves(tls) {
                            let hk = h3_listener(tls, key);
                            if hk >= 0 {
                                h3_ready(tls, hk, cfg, fresh, common, now, H);
                                continue;
                            }
                        }
                        if key != 0 { delivered(key, SOCKET_READY, ""); }
                        continue;
                    }
                    // The connection closed after the request was queued.
                    if cq.buf >= 0 { ring_give(r, cq.buf); }
                    continue;
                }
                let c .= conns[i];
                progress = false;
                let ok = if cq.send { sent(c, cq.res, cq.buf == -2) } else { received(c, cq) };
                if ok { touch(c); } else { close_conn(i); }
            }
            // Those listed before this pass, whose completions came first.
            for j in due {
                let i = (again[j] & 0xFFFFFFFF) as i64;
                guard i < conns.len && conns[i].tag == again[j] else { continue; }
                h2conns[conns[i].h2].again = false;
                // One that blocked meanwhile goes on as a send completes.
                if conns[i].state == OPEN && !conns[i].stalled { resume(conns[i], none); }
            }
            drop_first(again, due);
            if held.len > 0 { place_held(); }
            if waiting && wait_timers.count > 0 { expire_at_most(wait_timers, timer_clock(), TIMERS_A_PASS) { key => timed_out(key); }; }
            wake_all() { key, tag => delivered(key, tag, ""); };
            // After the timeouts and the wakes, so that what their HTTP/3
            // exchanges answered goes out now.
            if h3_serves(tls) {
                h3_tick(tls, cfg, fresh, common, now, H);
                fit_h3(-1);
            }
            let tick = now >= next_sweep;
            if tick {
                sweep();
                next_sweep = now + 1000;
            }
            for tag in shedding { shed(tag); }
            shedding.clear();
            rearm();
            // At cfg.max_conns, accepts go on while a quiet connection can
            // give way: once those found have gone busy, they stop, and
            // those that took clients past them hold them (place_held).
            if open >= cfg.max_conns && !stopping && !kept() { stop_accepting(); }
            for k in lfds.len {
                if !accepting[k] && !stopping && (!accept_failed[k] || closed || tick) && held.len == 0 &&
                   (open < cfg.max_conns || room()) {
                    ring_accept(r, lfds[k], ring_listener_tag(k));
                    accepting[k] = true;
                }
            }
            if !stopping && stops() != 0 { begin_stop(); }
            if stopping && (open == 0 && h3_count(tls) == 0 || now >= stop_by) { return Error { call: "", code: 0 }; }
        }
    }

    let handler_must_not_return_out_of_serve = hold_loop();
    call_worker(fresh, STARTED, 0, "", open + h3_count(tls), H);
    let failed = spin();
    let_go(handler_must_not_return_out_of_serve);
    for i in conns.len {
        let c .= conns[i];
        if c.fd >= 0 {
            abandon(c, H);
            if c.h2 >= 0 {
                h2_release(h2conns[c.h2], h2streams, spill, c.fd, H);
                h2conns.free(c.h2);
                c.h2 = -1;
            }
            if c.tls >= 0 {
                tls_close(tls, c.tls, c.fd, false);
                c.tls = -1;
            }
            net_close(c.fd);
        }
    }
    for h in held[held_at..] { net_close(h.fd); }
    if h3_serves(tls) { h3_end(tls, H); }
    close_own();
    // Submits the closes still queued, then frees the ring, and after it the
    // waker, which io_uring's poll of it holds until then.
    ring_wait(r, done, 0, 0);
    ring_destroy(r);
    close_waiting(box, waker);
    return failed;
}
