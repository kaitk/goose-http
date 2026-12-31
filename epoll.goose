// serve_epoll, the readiness loop: each worker has its own edge-triggered
// epoll instance (kqueue on macOS), and its own SO_REUSEPORT listener on Linux
// (net_listen), and nothing else is shared between workers. A connection
// belongs to the worker that accepted it, in a slot of that worker's pool.
namespace http;

import std;
import os;
import sys;
import message;
import h2;
import shared;
import budget;

// The epoll tag of Config.port's listener; Config.listeners[k]'s is
// EPOLL_LISTENER - 2 - k. A connection's is its slot.
let EPOLL_LISTENER: u64 = 0xFFFFFFFFFFFFFFFF;
// The waker's tag (net_waker): mail in the box, or a stop.
let EPOLL_WAKE: u64 = 0xFFFFFFFFFFFFFFFE;

fn epoll_listener_tag(k: i64) -> u64 {
    return if k == 0 { EPOLL_LISTENER } else { EPOLL_WAKE - (k as u64) };
}

// Between events, a connection holds only what its socket left over: the
// start of a request not yet whole, and responses the socket didn't take.
// Both are runs of the worker's spill pool, empty almost always.
struct EpollConn<S> {
    fd:        i32,     // -1 while the slot is free
    state:     u8,
    watch_out: bool,    // OUT is registered for buffered bytes or a file
    ready:     bool,    // another turn is owed for reads or an upgraded drain credit
    listed:    bool,    // in turns
    quiet:     u8   = 0,     // EMPTY and PAUSED: why no recv comes before the next edge
    shut:      bool = false, // the client shut its side (RDHUP)
    pass:      i64  = 0,     // the loop's pass that accepted it
    h2:        i32  = -1, // an h2 connection's H2Conn, in the worker's pool; -1 for HTTP/1.1,
    // and -2 for HTTP/1.1 that a TLS handshake's ALPN chose
    tls:      i32 = -1,    // a TLS connection's slot in the TlsServer (http.tls); -1 for none
    deadline: i64,         // the time after which the sweep closes it
    x:        Exchange<S>, // the request in progress past its handler's REQUEST call
    held:     u8[:],       // received and not yet answered
    out:      u8[:],       // still to send
}

// EpollConn.quiet: a recv found the socket empty, and no edge came since; and
// a dropped body (drop_input) used up Config.max_drain, so the connection
// reads no more until it drains, whatever edges come.
let EMPTY:  u8 = 1;
let PAUSED: u8 = 2;

// What a turn of answering did, for advance: whether it moved the exchange
// on, and whether it has more to write before it reads.
struct EpollTurn {
    moved: bool,
    full:  bool,
}

// How often in a turn a connection with more to write goes on answering, a
// write buffer's worth or a MORE at a time, while its socket takes it all.
// Then the loop's other work comes: a handler that writes slower than its
// client reads would keep the worker for as long as its response lasts.
let ROUNDS = 32;

// Serves HTTP as cfg says, answering each request with H, until a call fails
// or stop ends it, and returns its error, with every socket it opened
// closed. On Windows it fails at once with ENOSYS.
fn serve_epoll<H>(cfg: Config) -> Error {
    guard !cfg.head_first else { return Error { call: "head_first", code: EINVAL }; }
    return serve_epoll(cfg, false) { ev, st, out => whole(ev, out, H); };
}

// serve_epoll(cfg), with a handler H that's called for each Event of a
// request, with the request's state, which starts as fresh.
fn serve_epoll<S, H>(cfg: Config, fresh: S) -> Error {
    var plain = NoTls {};
    return epoll_loop(cfg, fresh, plain, H);
}

// A program without http.tls: no listener serves TLS, so the loop never
// calls these.
struct NoTls {}
fn tls_serves(t: NoTls&) -> bool { false }
fn tls_open(t: NoTls&) -> i32 { -1 }
fn tls_ready(t: NoTls&, k: i32) -> bool { false }
fn tls_quiet(t: NoTls&, k: i32) -> bool { false }
fn tls_h2(t: NoTls&, k: i32) -> bool { false }
fn tls_recv(t: NoTls&, k: i32, fd: i32, buf: u8[:]) -> i64, bool { return -1, false; }
fn tls_take(t: NoTls&, k: i32, bytes: const u8[:], out: u8[>..]&) -> bool { false }
fn tls_seal(t: NoTls&, k: i32, w: u8[>..]&, from: i64, last: bool) -> bool { false }
fn tls_seal_to(t: NoTls&, k: i32, data: const u8[:], out: u8[>..]&, last: bool) -> bool { false }
fn tls_close(t: NoTls&, k: i32, fd: i32, clean: bool) {}

// Nor HTTP/3 (http.h3), whose hooks the loops call only where h3_serves.
fn h3_serves(t: NoTls&) -> bool { false }
fn h3_listen(t: NoTls&, cfg: const Config&, k: i64) -> Error { Error { call: "h3", code: EINVAL } }
fn h3_listener(t: NoTls&, key: u64) -> i64 { -1 }
fn h3_ready<S, H>(t: NoTls&, k: i64, cfg: const Config&, fresh: const S&, common: const u8[:], now: i64) {}
fn h3_wait(t: NoTls&, now: i64, limit: i32) -> i32 { limit }
fn h3_tick<S, H>(t: NoTls&, cfg: const Config&, fresh: const S&, common: const u8[:], now: i64) {}
fn h3_delivered<H>(t: NoTls&, key: u64, tag: i32, bytes: const u8[:], common: const u8[:], now: i64) -> bool { false }
fn h3_timed_out<H>(t: NoTls&, key: u64, common: const u8[:], now: i64) -> bool { false }
fn h3_over(t: NoTls&) -> bool { false }
fn h3_make_room<H>(t: NoTls&, tcp_at: i64, now: i64, marked: bool = false) -> bool { false }
fn h3_stop(t: NoTls&, now: i64) {}
fn h3_count(t: NoTls&) -> i64 { 0 }
fn h3_end<H>(t: NoTls&) {}

// serve_epoll(cfg, fresh), with tls, a NoTls or http.tls's TlsServer, the
// TLS of the listeners that serve it. A TLS connection's bytes pass through
// tls between the socket and the worker's buffers: what it receives is
// decrypted into rbuf, and wbuf holds the bytes sealed for the socket
// before sealed, and the plaintext to seal after.
fn epoll_loop<S, H>(cfg: Config, fresh: S, tls) -> Error {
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
    // The listeners, Config.port's first, and whether each serves h2c or TLS.
    var lfds:   i32[..MAX_LISTENERS + 1]  = [];
    var h2c_at: bool[..MAX_LISTENERS + 1] = [];
    var tls_at: bool[..MAX_LISTENERS + 1] = [];
    var h3_at:  bool[..MAX_LISTENERS + 1] = [];
    for k in cfg.listeners.len + 1 {
        let h2c = if k == 0 { cfg.h2c } else { cfg.listeners[k - 1].h2c };
        let secure = if k == 0 { cfg.tls } else { cfg.listeners[k - 1].tls };
        let h3 = if k == 0 { cfg.h3 } else { cfg.listeners[k - 1].h3 };
        // h2c is h2 by prior knowledge, over TCP; over TLS, ALPN chooses it.
        guard !secure || !h2c && tls_serves(tls) else { return Error { call: "tls", code: EINVAL }; }
        guard !h3 || secure && h3_serves(tls) else { return Error { call: "h3", code: EINVAL }; }
        h2c_at.push(h2c);
        tls_at.push(secure);
        h3_at.push(h3);
    }
    let budgeted = budget_blocked(cfg);
    guard budgeted.code == 0 else { return budgeted; }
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
    let ep = net_epoll_create();
    guard ep >= 0 else {
        close_own();
        return Error { call: "epoll_create", code: -ep };
    }
    for fd, k in lfds {
        let added = net_epoll_ctl(ep, EPOLL_CTL_ADD, fd, EPOLLIN | EPOLLET, epoll_listener_tag(k));
        guard added >= 0 else {
            net_close(ep);
            close_own();
            return Error { call: "epoll_ctl", code: -added };
        }
    }
    let waker = net_waker(ep, EPOLL_WAKE);
    guard waker >= 0 else {
        net_close(ep);
        close_own();
        return Error { call: "waker", code: -waker };
    }
    net_stop_watch(waker);
    let box, opened = open_waiting(cfg, waker);
    guard opened.code == 0 else {
        close_waiting(box, waker);
        net_close(ep);
        close_own();
        return opened;
    }
    let waiting = box.handle.slot >= 0;
    // For wait_socket, which watches outbound sockets on ep.
    net_loop_bind(ep);
    if h3_serves(tls) {
        for k in lfds.len {
            if !h3_at[k] { continue; }
            let opened3 = h3_listen(tls, cfg, k);
            guard opened3.code == 0 else {
                h3_end(tls, H);
                net_loop_bind(-1);
                close_waiting(box, waker);
                net_close(ep);
                close_own();
                return opened3;
            }
        }
    }
    timer_reset(wait_timers, if waiting { cfg.max_waiting } else { 0 });
    // Connections owed another turn, by slot, for reads or a drain credit.
    var turns: u64[>..] = [];
    let nothing = Request { .. };
    let none = Event { kind: NO_EVENT, req: nothing, data: "", whole: false, trailers: "" };

    var stopping = false;
    var stop_by: i64 = 0;
    reusable[] var spill: u8[>..] = [];
    reusable var conns: EpollConn<S>[>..] = [];
    // Each slot's bytes unacknowledged at the last sweep (acked), or
    // negative for none.
    var unacked: i32[>..] = [];
    var open = 0;
    // Set when accepting stopped before the backlog was empty: at cfg.max_conns,
    // or at the fd limit (EMFILE). The listener's edge has passed, so the
    // loop retries until the backlog is empty, and the waiting clients keep
    // their place in it. One for each listener, and whether any is.
    var paused_at: bool[..MAX_LISTENERS + 1] = [];
    for fd in lfds { paused_at.push(false); }
    var paused = false;
    var accept_first = 0;
    // At cfg.max_conns, the connections that may give way (Quiet), the one
    // quiet longest last, whether a scan found them all, and whether it saw
    // one not read yet (roomy).
    var spare: Quiet[>..<] = [];
    var known = false;
    var unread = false;
    // With cfg.max_trusted, connections give way in guests' order, and when to
    // look for one that may again.
    let guarded = cfg.max_trusted > 0;
    var rescan_at: i64 = 0;
    // How many connections gave way since the last scan (look_paid).
    var given = 0;
    // h2c's connections and streams, empty unless a listener serves h2c;
    // the worker's scratch for them; and the stream a WAKE or TIMEOUT is
    // for, while go hands it on.
    reusable var h2conns: H2Conn[>..] = [];
    reusable var h2streams: H2Stream<S>[>..] = [];
    let h2blank = h2_blank(fresh);
    var h2out:    u8[>..] = [];
    var h2fields: u8[>..] = [];
    var h2pseudo: u8[>..] = [];
    var h2cookie: u8[>..] = [];
    var h2huff:   u8[>..] = [];
    var h2fb:     u8[>..] = [];
    var wake_at:  i64     = -1;
    // Once wbuf holds this much, h2's new streams and bodies wait for the
    // socket (h2_answer).
    let h2_hold = max(cfg.write_buffer, h2_pass_of(cfg));
    // The slot go drives.
    var driving: i64 = -1;
    // Whether the socket took output of the h2 connection drive drives.
    var took = false;
    // Whether files go out with sendfile: on Linux and macOS, whose shims
    // refuse fd -1 with EBADF.
    let direct = net_sendfile(-1, -1, 0, 0) != -ENOSYS;
    var now = net_clock_ms();
    var next_sweep = now + 1000;
    // epoll_wait's calls so far: an event of the batch a connection was
    // accepted in is for the one that held its slot before.
    var pass: i64 = 0;
    // On the heap: as a 112-byte array in the loop's frame, it cost the
    // io_uring loop 10-25 user instructions per request.
    var common: u8[>..]        = [];
    var date_s: i64            = -1;
    var events: PollEvent[256] = [PollEvent { events: 0, tag: 0 }; 256];
    // The driven connection's bytes: rbuf[..rlen] is received and not yet
    // answered, and wbuf[woff..] is still to send.
    var rbuf: u8[>..] = [];
    rbuf.resize(read_buffer(cfg), 0);
    var rlen = 0;
    var wbuf: u8[>..] = [];
    shared_name(wbuf);
    var woff = 0;
    // On a TLS connection, wbuf[..sealed] is sealed for the socket, and what
    // follows is plaintext still to seal.
    var sealed = 0;

    // Accepts from each listener that paused, first from the one after the
    // last that got a client: of a full worker's few places, one listener's
    // clients could take all.
    fn accept_all() {
        paused = false;
        let first = accept_first;
        for j in lfds.len {
            let k = (first + j) % lfds.len;
            if paused_at[k] && accept_from(k, true) { accept_first = k + 1; }
            paused = paused || paused_at[k];
        }
    }

    // Past cfg.max_conns, accepts only while a quiet connection can give
    // way, and only late, after the pass's events, which may hold a request
    // from one that seemed quiet: the rest wait in the backlog. Whether it
    // accepted any.
    fn accept_from(k: i64, late: bool) -> bool {
        var any = false;
        let retry = paused_at[k];
        paused_at[k] = true;
        paused = true;
        while open < cfg.max_conns || late && room() {
            let fd = net_accept(lfds[k], NONBLOCK);
            if fd == -EAGAIN {
                paused_at[k] = false;
                return any;
            }
            if fd == -EINTR || fd == -ECONNABORTED { continue; }
            guard fd >= 0 else {
                // EMFILE, ENFILE, or out of memory: try again later.
                if !retry { report(Error { call: "accept", code: -fd }); }
                return any;
            }
            any = true;
            if open >= cfg.max_conns { give_way(spare.pop().i); }
            let i = conns.alloc_index(EpollConn<S> { fd: fd, pass: pass, deadline: now + cfg.request_ms, .. });
            conns[i].x.stream.direct = direct;
            conns[i].x.stream.place = i as i32;
            if guarded { guest_new(i, now); }
            let r = net_epoll_ctl(ep, EPOLL_CTL_ADD, fd, EPOLLIN | EPOLLRDHUP | EPOLLET, i as u64);
            if r < 0 {
                report(Error { call: "epoll_ctl", code: -r });
                net_close(fd);
                conns[i].fd = -1;
                conns.free(i);
                continue;
            }
            conns[i].x.stream.later = MailAddress { box: box.handle, key: later_base(i) };
            if h2c_at[k] { conns[i].h2 = h2conns.alloc_index(h2_conn(cfg, now)) as i32; }
            if tls_at[k] {
                let t = tls_open(tls);
                // OpenSSL is out of memory: the client is turned away.
                if t < 0 {
                    net_close(fd);
                    conns[i].fd = -1;
                    conns.free(i);
                    continue;
                }
                conns[i].tls = t;
                // Files go through the record layer, read in pieces.
                conns[i].x.stream.direct = false;
            }
            open++;
        }
        return any;
    }

    fn close_conn(i: i64) {
        let c .= conns[i];
        // Before abandon, which ends the exchange's response.
        let clean = c.tls >= 0 && c.out.len == 0 && notifies(c.x);
        abandon(c, H);
        if c.h2 >= 0 {
            h2_release(h2conns[c.h2], h2streams, spill, c.fd, H);
            h2conns.free(c.h2);
            c.h2 = -1;
        }
        if c.tls >= 0 {
            // close_notify, or a failed handshake's alert, only where nothing
            // sealed is still waiting to go before it, and none for a
            // response cut or unfinished (notifies).
            tls_close(tls, c.tls, c.fd, clean);
            c.tls = -1;
        }
        // After every handler call with this connection's Reply: a peer
        // asked for after the close would be kept for the descriptor's next
        // connection (net_conn_peer).
        net_close(c.fd);
        c.fd = -1;
        if c.x.stream.file >= 0 {
            net_file_close(c.x.stream.file);
            c.x.stream.file = -1;
        }
        if c.held.len > 0 { spill.free_slice(c.held); }
        if c.out.len > 0 { spill.free_slice(c.out); }
        if i < unacked.len { unacked[i] = -1; }
        if guarded { guest_unmark(i, 0); }
        release_blocked(i);
        conns.free(i);
        open--;
    }

    // answer's DISCARDED, for the connection go drives: once a dropped body
    // has used up max_drain, it reads no more. Output goes on, held back by
    // write_buffer as any response's is.
    fn discarded(used: bool) -> bool {
        if used { conns[driving].quiet |= PAUSED; }
        return true;
    }

    // Moves a connection on as far as its socket allows, in the worker's
    // buffers, and keeps what's left over in spill. hup is whether the event
    // reported the client's side closed, and wake goes to answer first
    // (answer). False when the connection is done.
    fn drive(c: EpollConn<S>&, hup: bool, wake: const Event&) -> bool {
        rlen = c.held.len;
        if rlen > 0 {
            rbuf[..rlen].move_from(c.held);
            spill.free_slice(c.held);
            c.held = c.held[..0];
        }
        wbuf.clear();
        woff = 0;
        // Shared ranges go out from their blobs only on a plain socket.
        shared_gather(c.tls < 0);
        if c.out.len > 0 {
            wbuf.append(c.out);
            spill.free_slice(c.out);
            c.out = c.out[..0];
        }
        sealed = wbuf.len;
        // advance takes the answering as a block, so that its HTTP/1.1 copy
        // captures none of the h2 driver's state: one advance for both took
        // that state as 27 more arguments at each call, and stayed a C
        // function of its own, which cost an HTTP/1.1 request about 170
        // instructions (task 056).
        let going = if c.h2 >= 0 {
            // Whether a stream moved (h2_answer), and how far into wbuf the
            // last HEADERS or DATA left from before reaches.
            var streamed = false;
            var owed = wbuf.len - h2conns[c.h2].after;
            // The budget had no room for what c would hold (room_for).
            var refused = false;
            let going = advance(c, hup, wake) { c, ev =>
                // advance empties wbuf once the socket has taken all of it,
                // which is then blocked no more: what c's streams go on to
                // hold may need that room.
                if wbuf.len == 0 {
                    release_blocked(driving);
                    owed = 0;
                    h2conns[c.h2].after = 0;
                    h2conns[c.h2].wrote = false;
                }
                let rest, full, moved = h2_answer(c, driving, h2conns[c.h2], h2streams, spill, rbuf, rlen, wbuf,
                                                  cfg.write_buffer, h2_hold, H2_UNSENT, h2out, h2fields, h2pseudo, h2cookie, h2huff, h2fb,
                                                  common, cfg, h2blank, stopping, now, ev, wake_at, H, room_for);
                if moved { streamed = true; }
                if c.state == DRAINING {
                    refused = true;
                    wbuf.clear();
                    woff = 0;
                    sealed = 0;
                }
                rlen = rest;
                // advance's progress is then the socket's alone (wait).
                EpollTurn { moved: false, full: full }
            };
            if going && c.state != DRAINING { time_h2(c, owed, streamed); }
            going && !refused
        } else {
            advance(c, hup, wake) { c, ev =>
                let rest, done, full = answer(c, rbuf, rlen, wbuf, common, cfg, fresh, stopping, now, ev, H, discarded) { false };
                rlen = rest;
                EpollTurn { moved: done > 0, full: full }
            }
        };
        // Gathering ends with the turn: a CLOSED or HTTP/3 handler, outside
        // it, copies into its own output.
        guard going else {
            shared_gather(false);
            return false;
        }
        if rlen > 0 {
            c.held = spill.alloc_slice(rlen);
            c.held.move_from(rbuf[..rlen]);
        }
        if shared_pending() > 0 {
            // What of wbuf and the ranges deferred into it the socket didn't take.
            let left = wbuf.len + shared_pending() - woff;
            c.out = spill.alloc_slice(left);
            guard shared_flatten(wbuf, woff, c.out) == left else { return false; }
        } else if woff < wbuf.len {
            c.out = spill.alloc_slice(wbuf.len - woff);
            c.out.move_from(wbuf[woff..]);
        }
        shared_gather(false);
        return true;
    }

    // Registers OUT while the connection has bytes the socket didn't take, and
    // drops it once they're sent, as libuv does: kqueue reports EV_CLEAR's
    // write filter as each ACK frees buffer space, a wake-up per response.
    // False if epoll_ctl fails.
    fn watch(i: i64) -> bool {
        let c .= conns[i];
        let want = c.out.len > 0 || c.x.stream.file >= 0;
        if !want && !c.watch_out { return true; }
        if want != c.watch_out {
            let out: u32 = if want { EPOLLOUT } else { 0 };
            let r = net_epoll_ctl(ep, EPOLL_CTL_MOD, c.fd, EPOLLIN | out | EPOLLRDHUP | EPOLLET, i as u64);
            if r < 0 {
                report(Error { call: "epoll_ctl", code: -r });
                return false;
            }
            c.watch_out = want;
            if guarded && !want { guest_turn(i); }
        }
        // OUT can stay armed as a buffered write gives way to a file or
        // the next response queues behind it.
        if c.out.len == 0 { release_blocked(i); }
        else {
            var victim = charge_blocked(i);
            while victim >= 0 {
                net_reset(conns[victim].fd);
                // go closes i itself when this returns false.
                if victim == i { return false; }
                close_conn(victim);
                victim = charge_over();
            }
        }
        return true;
    }

    // Room in the worker's budget for n bytes more that h2 connection i, which
    // go drives, is to hold for its streams (h2_answer). The connections that
    // go for them close here, as watch's do: go's callers look at a slot again
    // before they use it. False where i is to go, which go then resets.
    fn room_for(i: i64, n: i64) -> bool {
        let fits = charge_held(i, n) { victim =>
            net_reset(conns[victim].fd);
            close_conn(victim);
        };
        guard fits else {
            net_reset(conns[i].fd);
            return false;
        }
        guard h3_serves(tls) && !fit_h3(i) else { return true; }
        release_held(i, n);
        net_reset(conns[i].fd);
        return false;
    }

    // Ends connections until HTTP/3's and those charged fit the share
    // together (h3_make_room). False where it's driven, the one go drives, or
    // -1, that is to go. That one has just moved.
    fn fit_h3(driven: i64) -> bool {
        while h3_over(tls) {
            let i, at, marked = charge_stillest() {
                if it == driven { now } else { conns[it].deadline - (if conns[it].h2 >= 0 { cfg.idle_ms } else { cfg.write_ms }) }
            };
            guard h3_make_room(tls, at, now, marked, H) else { break; }
            if i == driven { return false; }
            net_reset(conns[i].fd);
            close_conn(i);
        }
        return true;
    }

    // Answers what it can, sends the responses in one send, and reads more.
    // Edge-triggered epoll reports a socket again only after its state
    // changes, so this returns only once a send would block, the socket is
    // empty, the connection is done, which is false, or its read or drain-credit
    // budget, or its ROUNDS, sets ready for another turn (go). A recv that
    // filled less than it was given emptied the socket, and the next byte to
    // arrive raises a new event, so it isn't followed by a recv that would
    // block, unless hup: a close that arrived with the last bytes raises none.
    // While the exchange waits, it stops reading once rbuf is full; an
    // upgraded one's answer takes what arrives (holds_input). A answers,
    // given c and ev, and returns an EpollTurn.
    fn advance<A>(c: EpollConn<S>&, hup: bool, wake: const Event&) -> bool {
        var progress = false;
        var drained = false;
        var credited = false;
        var got = 0;
        var rounds = 0;
        c.ready = false;
        var ev = wake;
        loop {
            var full = false;
            // A response whose body has ended or was dropped goes on with
            // MORE without input.
            if c.state == OPEN && (c.h2 >= 0 || c.x.stream.file < 0 &&
                                   (rlen > 0 || c.x.stream.open && (c.x.body == BodyReader.None || c.x.body == BodyReader.Discard) ||
                                    ev.kind != NO_EVENT)) {
                let turn = A(c, ev);
                ev.kind = NO_EVENT;
                if turn.moved { progress = true; }
                full = turn.full;
            }
            if c.tls >= 0 {
                guard tls_seal(tls, c.tls, wbuf, sealed, c.state == CLOSING && notifies(c.x)) else { return false; }
                sealed = wbuf.len;
            }
            while woff < wbuf.len + shared_pending() {
                let w = if shared_pending() > 0 { shared_send(c.fd, wbuf, woff) } else { net_send(c.fd, wbuf[woff..]) };
                if w == -EAGAIN {
                    if c.x.body == BodyReader.Discard {
                        got = throw_away(c, got);
                        guard got >= 0 else { return false; }
                    }
                    return wait(c, progress);
                }
                if w == -EINTR { continue; }
                guard w > 0 else { return false; }   // EPIPE, ECONNRESET: the client left
                woff += w;
                progress = true;
            }
            wbuf.clear();
            woff = 0;
            sealed = 0;
            shared_settle();
            // A publisher whose client shut its side gets no more credits: it
            // reads what's left, and the recv that finds the end closes it.
            if c.x.stream.framing == Framing.RawDrain && c.state == OPEN && c.x.stream.open && !c.shut {
                // One credit per turn keeps a publisher with a fast reader
                // from delaying other sockets, mail, and the timer sweep.
                if credited {
                    c.ready = true;
                    return wait(c, progress);
                }
                credited = true;
                c.x.stream.framing = Framing.Raw;
                ev = Event { kind: DRAINED, req: nothing, data: "", whole: false, trailers: "" };
                continue;
            }
            while c.x.stream.file >= 0 {
                let s .= c.x.stream;
                let w = net_sendfile(c.fd, s.file, s.file_off, s.file_left);
                if w == -EAGAIN {
                    if c.x.body == BodyReader.Discard {
                        got = throw_away(c, got);
                        guard got >= 0 else { return false; }
                    }
                    return wait(c, progress);
                }
                if w == -EINTR { continue; }
                // The client left, or the file ended short of what the head
                // promised.
                guard w > 0 else { return false; }
                s.file_off += w;
                s.file_left -= w;
                progress = true;
                if s.file_left == 0 {
                    net_file_close(s.file);
                    s.file = -1;
                    full = true;    // to answer what arrived meanwhile
                }
            }
            if c.state != OPEN {
                // h2's preface (answer): go hands the connection to h2_answer.
                if c.state == PREFACE {
                    c.ready = true;
                    return wait(c, progress);
                }
                if c.state == CLOSING {
                    net_shutdown(c.fd, SHUT_WR);
                    c.state = DRAINING;
                    c.deadline = now + cfg.linger_ms;
                    // A dropped body's pause ends: the linger reads what
                    // waits now, with no edge to come for it, and what's left
                    // of max_drain besides, which a response the socket took
                    // at once left unread.
                    if c.x.body == BodyReader.Discard {
                        c.x.taken = min(c.x.taken - cfg.max_drain, 0);
                        c.quiet = 0;
                        drained = false;
                    } else {
                        c.x.taken = 0;
                    }
                }
            }
            if full {
                // What an h2 client sent since the last turn comes before
                // more of a long response.
                if c.h2 >= 0 && rounds == 0 {
                    let n = look(c, got);
                    got += n;
                    if n > 0 { drained = false; }
                }
                rounds++;
                if rounds < ROUNDS { continue; }
                c.ready = true;
                return wait(c, progress);
            }
            if drained { return wait(c, progress); }
            if cfg.max_read > 0 && got >= cfg.max_read {
                c.ready = true;
                return wait(c, progress);
            }
            // answer leaves rbuf full only to refuse the request with 431 or
            // 413, so an OPEN connection always has room to read into.
            if rlen == 0 { c.x.since = now; }
            let room = if c.state == DRAINING { rbuf.len } else { rbuf.len - rlen };
            if room == 0 && c.x.stream.waiting { return wait(c, progress); }
            if c.tls >= 0 && c.state == OPEN {
                if c.quiet & PAUSED != 0 { return wait(c, progress); }
                // 0: the handshake has bytes to send before it reads more.
                let r, empty = tls_recv(tls, c.tls, c.fd, rbuf[rlen..]);
                if r == -EAGAIN { return wait(c, progress); }
                if r == 0 {
                    drained = false;
                    continue;
                }
                guard r > 0 else { return false; }   // closed, reset, or a failed handshake
                got += r;
                rlen += r;
                drained = empty && !hup && !c.shut;
                // The first plaintext: if ALPN chose h2, the preface goes to
                // the h2 driver, never to answer, in the turn go lists the
                // connection for.
                if c.h2 == -1 {
                    if tls_h2(tls, c.tls) {
                        c.ready = true;
                        return wait(c, progress);
                    }
                    c.h2 = -2;
                }
                continue;
            }
            // A WAKE that finds the socket as the last recv left it reads nothing: the
            // next byte or close raises an edge, which clears EMPTY. A pause
            // lasts until the linger.
            if c.quiet != 0 { return wait(c, progress); }
            let r = if c.state == DRAINING { net_recv(c.fd, rbuf) }
                    else { net_recv(c.fd, rbuf[rlen..]) };
            if r == -EAGAIN {
                c.quiet = EMPTY;
                return wait(c, progress);
            }
            if r == -EINTR { continue; }
            guard r > 0 else {
                // A client that shuts its side after a dropped body still
                // gets the response.
                if r == 0 && c.x.body == BodyReader.Discard && c.state == OPEN {
                    c.quiet = EMPTY;
                    return wait(c, progress);
                }
                return false;   // the client closed or reset
            }
            if c.state == DRAINING {
                c.x.taken += r;
                guard c.x.taken <= LINGER_BYTES else { return false; }
            }
            got += r;
            if c.state == OPEN { rlen += r; }
            drained = r < room && !hup && !c.shut;
            c.quiet = if drained { EMPTY } else { 0 };
        }
    }

    // While c's send would block, open or closing, a dropped body
    // (drop_input) that comes is thrown away, up to max_drain, so a client
    // that sends it whole before it reads gets its response; the next OUT
    // edge goes on. got is advance's read budget used: this returns it, or
    // -1 to close.
    fn throw_away(c: EpollConn<S>&, got: i64) -> i64 {
        var n = got;
        while (c.state == OPEN || c.state == CLOSING) && c.quiet == 0 && rlen < rbuf.len {
            if cfg.max_read > 0 && n >= cfg.max_read {
                c.ready = true;
                break;
            }
            var r: i64 = 0;
            if c.tls >= 0 {
                let t, _ = tls_recv(tls, c.tls, c.fd, rbuf[rlen..]);
                // TLS has bytes to send first: they go with the output.
                if t == 0 { break; }
                r = t;
            } else {
                r = net_recv(c.fd, rbuf[rlen..]);
                // The client shut its side: the response goes on.
                if r == 0 {
                    c.quiet = EMPTY;
                    break;
                }
            }
            if r == -EINTR { continue; }
            if r == -EAGAIN {
                c.quiet = EMPTY;
                break;
            }
            guard r > 0 else { return -1; }
            n += r;
            c.x.taken += r;
            if c.x.taken >= cfg.max_drain { c.quiet = PAUSED; }
        }
        return n;
    }

    // Reads once from h2 connection c, whose streams have more to write, so
    // that a new request, a reset or credit doesn't wait for them. Returns the
    // bytes it added to rbuf. An end or an error stays for advance to find, or
    // for the next send. got is advance's read budget used.
    fn look(c: EpollConn<S>&, got: i64) -> i64 {
        guard c.state == OPEN && c.quiet == 0 && rlen < rbuf.len && (cfg.max_read <= 0 || got < cfg.max_read) else { return 0; }
        if c.tls >= 0 {
            let n, _ = tls_recv(tls, c.tls, c.fd, rbuf[rlen..]);
            guard n > 0 else { return 0; }
            rlen += n;
            return n;
        }
        let room = rbuf.len - rlen;
        let n = net_recv(c.fd, rbuf[rlen..]);
        if n == -EAGAIN { c.quiet = EMPTY; }
        guard n > 0 else { return 0; }
        rlen += n;
        // A close may have come with the last bytes (advance).
        if n < room && !c.shut { c.quiet = EMPTY; }
        return n;
    }

    // Moves the deadline of an h2 connection that's waiting on its socket:
    // idle_ms from a stream's last move (h2_answer), since PINGs and other
    // control frames, which cost a client nothing, don't keep a stalled
    // stream. While a response's frames wait for the socket, it's from when
    // the socket last took some (h2_moves). A stream that waits with nothing
    // unsent has later's limit instead (sweep).
    fn time_h2(c: EpollConn<S>&, owed: i64, streamed: bool) {
        let h .= h2conns[c.h2];
        let left = wbuf.len - woff;
        let first = !h.owes && h.after == 0;
        h.after = if h.wrote { 0 } else { left - max(min(owed, wbuf.len) - woff, 0) };
        h.wrote = false;
        // Control frames that end what h2_waits gives c have idle_ms from here.
        let ends = first && left > 0 && h.after == left && h2_waits(h, h2streams);
        if h2_moves(h, left, took, streamed || ends) { c.deadline = now + cfg.idle_ms; }
    }

    // Moves the deadline of a connection that's waiting on its socket.
    // Progress restarts the clock; the first bytes of a request after an
    // idle spell shorten it. drive moves an h2 connection's (time_h2).
    fn wait(c: EpollConn<S>&, progress: bool) -> bool {
        if c.h2 >= 0 {
            took = progress;
            return true;
        }
        guard c.state != DRAINING else { return true; }
        // A handshake has request_ms from the accept, however it progresses.
        guard c.tls < 0 || tls_ready(tls, c.tls) else { return true; }
        let writing = woff < wbuf.len + shared_pending() || c.x.stream.file >= 0;
        let idle = rlen == 0 && c.x.body == BodyReader.None && !c.x.stream.open && !c.x.stream.waiting && !writing;
        if progress {
            c.deadline = now + (if idle { cfg.idle_ms } else { busy_ms(c, writing, cfg) });
            if writing { refilled(c, driving); }
        } else if !idle { c.deadline = min(c.deadline, now + busy_ms(c, writing, cfg)); }
        return true;
    }

    // Closes the connections past their deadline. One still waiting for the
    // rest of a request is sent a 408 first, if its socket takes it, and then
    // shut down and drained as any refusal is. An exchange that waits with
    // nothing unsent has its own time limit instead. An h2 connection kept
    // open has its stalled streams reset (stalls).
    fn sweep() {
        for i in conns.len {
            let c .= conns[i];
            if c.fd < 0 { continue; }
            acked(c, i);
            // The ring's sweep tests for OPEN too, since its notify closes one
            // that waits. Here a connection that waits is always OPEN: answer
            // ends a wait before it closes (fail, call), bye gets none that
            // waits, and a client's close_notify closes at once.
            if c.deadline > now || (c.x.stream.waiting && c.out.len == 0) {
                if c.h2 >= 0 { stalls(i); }
                continue;
            }
            if c.h2 >= 0 {
                let h .= h2conns[c.h2];
                if c.state == OPEN && c.out.len == 0 {
                    if h2_waits(h, h2streams) {
                        stalls(i);
                        continue;
                    }
                    // An idle one is sent GOAWAY (RFC 9113 §9.1).
                    if h.streams.len == 0 {
                        wbuf.clear();
                        h2_write_goaway(wbuf, h.last_stream, H2_NO_ERROR);
                        h.goaway = true;
                        if bye(c) { continue; }
                    }
                }
                close_conn(i);
                continue;
            }
            // A handshake that didn't finish in time gets no 408.
            if owes_408(c, c.out.len > 0 || c.x.stream.file >= 0) && (c.tls < 0 || tls_ready(tls, c.tls)) {
                wbuf.clear();
                refuse(wbuf, 408, common);
                // A 408 the socket didn't take is no refusal for CLOSED.
                if bye(c) {
                    refused(c.x, 408);
                    continue;
                }
            }
            close_conn(i);
        }
        known = false;
    }

    // When slot i's connection fell quiet (quiet_since), if it may give way
    // at cfg.max_conns, or NOT_QUIET: OPEN, with nothing received, unread,
    // or to send, between requests or with no h2 stream begun, and over TLS
    // before its handshake begins or after it ends. One accepted in this
    // pass hasn't been read yet.
    fn quiet_at(i: i64) -> i64 {
        let c .= conns[i];
        guard c.fd >= 0 && c.state == OPEN && c.out.len == 0 && c.held.len == 0 && !c.ready else { return NOT_QUIET; }
        guard c.pass != pass else { return NOT_YET; }
        if c.h2 >= 0 { return if h2_calm(h2conns[c.h2]) { quiet_since(c, !h2conns[c.h2].started, cfg) } else { NOT_QUIET }; }
        guard idle(c) && c.x.stream.file < 0 && (c.tls < 0 || tls_quiet(tls, c.tls)) else { return NOT_QUIET; }
        return quiet_since(c, c.x.served == 0, cfg);
    }

    // As quiet_at, with cfg.max_trusted: any connection that isn't marked, in
    // guest_since's order.
    fn guest_at(i: i64) -> i64 {
        let c .= conns[i];
        guard c.fd >= 0 else { return NOT_QUIET; }
        let over = if c.h2 < 0 { guest_over(c) } else { c.state != OPEN || c.held.len == 0 && h2_calm(h2conns[c.h2]) && h2conns[c.h2].last_stream > 0 };
        return guest_since(guests[i], over && c.out.len == 0 && c.x.stream.file < 0, quiet_at(i), now);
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

    // Closes quiet connection i for a client accepted past cfg.max_conns,
    // after GOAWAY on h2 and close_notify on TLS, sent at once, as nginx
    // does: a lingering close would keep the slot. Nothing waits to go
    // before them. A guest that isn't quiet just closes.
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
        if wbuf.len > 0 { net_send(c.fd, wbuf); }
        wbuf.clear();
        close_conn(i);
    }

    // Restarts write_ms for connection c, in slot i, whose output waits for
    // its socket, once its client has acknowledged ACK_STEP bytes since
    // (acked_step). Linux reports a full socket writable only once about a
    // third of the send buffer is free, which a slow reader of a large
    // buffer, taking bytes all along, can take longer than write_ms to free.
    // max keeps a longer deadline that the socket's next take would replace
    // anyway.
    fn acked(c: EpollConn<S>&, i: i64) {
        let writing = c.out.len > 0 || c.x.stream.file >= 0;
        let q = if sampled(c, writing) && (c.tls < 0 || tls_ready(tls, c.tls)) { net_unacked(c.fd) } else { -1 };
        guard q >= 0 || i < unacked.len else { return; }
        if i >= unacked.len { unacked.resize(i + 1, -1); }
        let base, moved = acked_step(unacked[i], q);
        if moved { c.deadline = max(c.deadline, now + cfg.write_ms); }
        unacked[i] = base;
    }

    // The socket of connection c, in slot i, took more while output waits: a
    // baseline the sweep has for it rises with what the socket holds now. The
    // next sweep would take the higher count as the baseline, and miss what
    // the client acknowledged since the send.
    fn refilled(c: EpollConn<S>&, i: i64) {
        guard i < unacked.len && unacked[i] > 0 else { return; }
        unacked[i] = max(unacked[i], net_unacked(c.fd));
    }

    // Resets the streams of h2 connection i, which its deadline keeps, that
    // flow control has stalled for write_ms (h2_stalled): its next turn
    // reaches h2_answer, which resets them. A turn, rather than a drive
    // here: a call of go from the sweep cost an HTTP/1.1 request about 250
    // instructions, in how gcc then compiled the loop.
    fn stalls(i: i64) {
        let c .= conns[i];
        let unseen = if c.out.len > 0 { now - next_sweep + 1000 } else { 0 };
        guard c.state == OPEN && h2_stalled(h2conns[c.h2], h2streams, now, cfg.write_ms, unseen) else { return; }
        h2conns[c.h2].expire = true;
        c.ready = true;
        if !c.listed {
            c.listed = true;
            turns.push(i as u64);
        }
    }

    // Sends wbuf, a refusal or a GOAWAY, in one send, with close_notify after
    // it over TLS, then shuts the connection down and gives the client
    // cfg.linger_ms to close. False when the socket didn't take it all.
    fn bye(c: EpollConn<S>&) -> bool {
        if c.tls >= 0 && !tls_seal(tls, c.tls, wbuf, 0, true) { wbuf.clear(); }
        let sent = wbuf.len > 0 && net_send(c.fd, wbuf) == wbuf.len;
        wbuf.clear();
        guard sent else { return false; }
        if c.held.len > 0 {
            spill.free_slice(c.held);
            c.held = c.held[..0];
        }
        net_shutdown(c.fd, SHUT_WR);
        c.state = DRAINING;
        c.deadline = now + cfg.linger_ms;
        c.x.taken = 0;
        return true;
    }

    // Whether the last wait returned events. Under load the next ones are
    // usually queued by the time a batch is done, so the next wait only polls,
    // and the worker sleeps only after a poll comes back empty: that skips the
    // wakeup a blocking wait costs each batch.
    // Closes the listener and the connections between requests, and gives
    // the rest cfg.grace_ms to finish.
    fn begin_stop() {
        stopping = true;
        stop_by = now + cfg.grace_ms;
        close_own();
        for k in lfds.len {
            lfds[k] = -1;
            paused_at[k] = false;
        }
        paused = false;
        if h3_serves(tls) { h3_stop(tls, now); }
        for i in conns.len {
            let c .= conns[i];
            // An h2c connection sends GOAWAY, and closes once its streams end.
            if c.fd >= 0 && c.h2 >= 0 { go(i, false, none); }
            else if c.fd >= 0 && c.state == OPEN && idle(c) && c.out.len == 0 && c.x.stream.file < 0 { close_conn(i); }
            else if c.fd >= 0 && c.x.stream.waiting { c.x.keep_alive = false; }
        }
    }

    // Goes on with the exchange of connection i, which waited, with ev, its
    // WAKE or TIMEOUT, and then with what it holds. The handler's call isn't
    // progress where output was unsent already and the socket took none of it
    // (woff), or a handler that pauses its response would keep a client that
    // doesn't read. h2's deadline moves with its streams alone.
    fn resume(i: i64, ev: const Event&) {
        let stuck = conns[i].h2 < 0 && conns[i].out.len > 0;
        let due = conns[i].deadline;
        go(i, false, ev);
        // Every handler call ends in retire, so a wait still live is one
        // whose event advance couldn't deliver, behind a blocked file: it's
        // lost, and its timer and reply address go back, as at a return.
        if conns[i].fd >= 0 { retire(conns[i].x.stream); }
        if stuck && woff == 0 && conns[i].fd >= 0 && conns[i].out.len > 0 { conns[i].deadline = min(due, conns[i].deadline); }
    }

    // Drives connection i, and lists it for another turn after cfg.max_read,
    // a drain credit or its ROUNDS: none needs another socket edge to resume.
    fn go(i: i64, hup: bool, ev: const Event&) {
        driving = i;
        guard drive(conns[i], hup, ev) && watch(i) else {
            close_conn(i);
            return;
        }
        let c .= conns[i];
        if c.ready && !c.listed {
            c.listed = true;
            turns.push(i as u64);
            // advance stopped at an h2 preface (h2c's, or ALPN's): the
            // connection's h2 state, here, off the request path, before any
            // event drives it.
            if c.state == PREFACE {
                c.state = OPEN;
                c.h2 = h2conns.alloc_index(h2_conn(cfg, now)) as i32;
            } else if c.h2 == -1 && c.tls >= 0 && tls_h2(tls, c.tls) {
                c.h2 = h2conns.alloc_index(h2_conn(cfg, now)) as i32;
            }
        }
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
            let i = h2streams[k].slot;
            guard conns[i].fd >= 0 && conns[i].state == OPEN else { return; }
            // The wait's timer stays booked through the call, for wait_on;
            // retire gives it back unless the handler waits again.
            let kind = mail_kind(h2streams[k].x.stream, key);
            h2streams[k].x.stream.waiting = false;
            wake_at = k;
            let ev = Event { kind: kind, req: nothing, data: bytes, whole: false, trailers: "", tag: tag };
            resume(i, ev);
            wake_at = -1;
            return;
        }
        let i = later_slot(key);
        guard i < conns.len && waits_for(conns[i], key) else { return; }
        let kind = mail_kind(conns[i].x.stream, key);
        conns[i].x.stream.waiting = false;
        let ev = Event { kind: kind, req: nothing, data: bytes, whole: false, trailers: "", tag: tag };
        resume(i, ev);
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
            let i = st.slot;
            guard st.x.stream.waiting && conns[i].fd >= 0 && conns[i].state == OPEN else { return; }
            st.x.stream.waiting = false;
            retire(st.x.stream);
            wake_at = k;
            let ev = Event { kind: TIMEOUT, req: nothing, data: "", whole: false, trailers: "" };
            resume(i, ev);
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
        resume(i, ev);
    }

    var hot = false;
    var failed = Error { call: "", code: 0 };
    let handler_must_not_return_out_of_serve = hold_loop();
    call_worker(fresh, STARTED, 0, "", open + h3_count(tls), H);
    loop {
        // A wait ends within a second, for the sweep and a paused accept's
        // retry, or at the next timer, rounded up to the millisecond that
        // epoll_wait takes; the waker ends it for mail and a stop.
        var timeout: i32 = if hot || turns.len > 0 || woken_n > 0 { 0 } else { ((wait_for(wait_timers) + 999) / 1000) as i32 };
        if h3_serves(tls) { timeout = h3_wait(tls, now, timeout); }
        // Clients wait for a guest's time to end.
        if guarded && paused && open >= cfg.max_conns { timeout = min(timeout, guest_look_ms as i32); }
        let n = net_epoll_wait(ep, events, timeout);
        pass++;
        if n == -EINTR { continue; }
        guard n >= 0 else {
            failed = Error { call: "epoll_wait", code: -n };
            break;
        }
        hot = n > 0;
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
        for ev in events[..n] {
            if ev.tag == EPOLL_LISTENER || (ev.tag < EPOLL_WAKE && ev.tag >= EPOLL_WAKE - MAX_LISTENERS) {
                let k: i64 = if ev.tag == EPOLL_LISTENER { 0 } else { (EPOLL_WAKE - ev.tag) as i64 };
                if k < lfds.len && lfds[k] >= 0 { accept_from(k, false); }
                continue;
            }
            if ev.tag == EPOLL_WAKE {
                // A worker's mail asks its wakes now, as mail did, not after the pass's other events.
                if waiting { mail_take(box) { key, tag, bytes => delivered(key, tag, bytes); }; wake_all() { key, tag => delivered(key, tag, ""); }; }
                continue;
            }
            if h3_serves(tls) {
                let hk = h3_listener(tls, ev.tag);
                if hk >= 0 {
                    h3_ready(tls, hk, cfg, fresh, common, now, H);
                    continue;
                }
            }
            // An outbound socket that wait_socket armed with its exchange's key.
            if waiting && ev.tag >= SOCKET_KEYS {
                delivered(ev.tag, SOCKET_READY, "");
                continue;
            }
            let i = ev.tag as i64;
            // A WAKE earlier in the batch may have closed it, and an accept
            // given its slot to another.
            if conns[i].fd < 0 || conns[i].pass == pass { continue; }
            conns[i].quiet &= PAUSED;
            // The turns below pass hup without an event, so the shutdown is kept here.
            if ev.events & EPOLLRDHUP != 0 { conns[i].shut = true; }
            go(i, ev.events & (EPOLLRDHUP | EPOLLHUP | EPOLLERR) != 0, none);
        }
        // One more turn each for the connections listed so far, after this
        // pass's events. A slot that closed and opened again since has ready
        // unset. hup, since a close may have come with the bytes left.
        let listed = turns.len;
        for k in listed {
            let i = turns[k] as i64;
            conns[i].listed = false;
            if conns[i].fd >= 0 && conns[i].ready { go(i, true, none); }
        }
        drop_first(turns, listed);
        wake_all() { key, tag => delivered(key, tag, ""); };
        if waiting && wait_timers.count > 0 { expire(wait_timers, timer_clock()) { key => timed_out(key); }; }
        // After the wakes and the timeouts, so that what their HTTP/3
        // exchanges answered goes out now.
        if h3_serves(tls) {
            h3_tick(tls, cfg, fresh, common, now, H);
            fit_h3(-1);
        }
        if now >= next_sweep {
            sweep();
            next_sweep = now + 1000;
        }
        if paused { accept_all(); }
        if !stopping && stops() != 0 { begin_stop(); }
        if stopping && (open == 0 && h3_count(tls) == 0 || now >= stop_by) { break; }
    }
    let_go(handler_must_not_return_out_of_serve);
    for i in conns.len {
        if conns[i].fd >= 0 { close_conn(i); }
    }
    if h3_serves(tls) { h3_end(tls, H); }
    net_loop_bind(-1);
    close_waiting(box, waker);
    net_close(ep);
    close_own();
    return failed;
}
