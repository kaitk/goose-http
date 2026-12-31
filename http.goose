// goose-http: an HTTP/1.1 server for Goose programs, with an event loop per
// worker and nothing shared between workers. A program calls one of two
// loops from a thread_fn of its own, with its handler:
//
//   http::serve(cfg) { req, body, out => ... }        io_uring on Linux, IOCP on Windows,
//                                                      emulated over kqueue on macOS
//   http::serve_epoll(cfg) { req, body, out => ... }  epoll on Linux, kqueue on macOS
//
// The handler gets the parsed request (Request, message.goose), its body, and
// a Reply to write one whole response into. Goose compiles a generic function
// only where it's called, so the loop a program doesn't call isn't in it.
//
// For bodies and responses of any size, each loop also takes a handler that
// it calls again for each piece of the exchange (Event), with state of the
// program's own type that starts each request as fresh:
//
//   http::serve(cfg, fresh) { ev, st, out => ... }
//   http::serve_epoll(cfg, fresh) { ev, st, out => ... }
namespace http;

import std;
import os;
import message;
import sys;
import ring;
import epoll;
import uring;
import router;
import file;
import media;
import shared;
import cookie;
import auth;
import form;
import forwarded;
import timers;
import mail;
import lane;
import socket;
import budget;

// A listener beside Config.port's, at Config.address: its port, and whether
// it serves h2c, HTTP/2 with prior knowledge (h2.goose), or HTTP/1.1 over
// TLS (http.tls), rather than HTTP/1.1; and with h3, HTTP/3 over QUIC on a
// UDP socket on the same port too (http.h3), which needs tls.
struct Listener {
    port: i32  = 0,
    h2c:  bool = false,
    tls:  bool = false,
    h3:   bool = false,
}

// The most listeners a loop takes beside Config.port's.
let MAX_LISTENERS = 3;

// The server's settings. Each worker gets a copy, as thread_spawn copies
// flat values.
struct Config {
    // Where to listen: an IPv4 address, an IPv6 one, bare or in brackets,
    // "::" for every address, IPv6 and, unless ipv6_only, IPv4, or
    // "unix:PATH" for a Unix socket at PATH, on Linux and macOS. Empty is
    // every IPv4 address (127.0.0.1 on Windows).
    address:   u8[..112] = "",
    ipv6_only: bool      = false,
    port:      i32       = 8080,
    // Whether port's listener serves h2c or TLS rather than HTTP/1.1, and
    // the listeners beside it, each with its own port and mode. TLS needs
    // the module http.tls and the loops' forms that take a TlsServer. On
    // Windows, serve takes one listener (ring_listeners), and fails with
    // ENOSYS on more, and on a TLS listener so far.
    h2c: bool = false,
    tls: bool = false,
    // Whether port's listener serves HTTP/3 too, as Listener.h3 says. It
    // needs the module http.h3 and the loops' forms that take an H3Server.
    h3:        bool                      = false,
    listeners: Listener[..MAX_LISTENERS] = [],
    // HTTP/2: the most streams a client may have open on a connection, up to
    // 256 (SETTINGS_MAX_CONCURRENT_STREAMS), and what it may send before a
    // WINDOW_UPDATE on each stream and on the connection.
    h2_max_streams:   i64 = 128,
    h2_stream_window: i64 = 65535,
    h2_conn_window:   i64 = 1048576,
    // 0 for one per hardware thread, or on macOS one per performance core
    // (worker_count).
    workers: i64 = 0,
    backlog: i32 = 4096,
    // The most connections one worker holds. The default lets one worker take
    // TechEmpower's largest run, 16,384 connections, alone. Past it, an idle
    // connection gives way to each client accepted (Quiet), and with none
    // idle, clients wait in the backlog. From 1 to 2^20,
    // the slots a later key has room for, or 2^20 - 1 with a box
    // (mail_slots and max_waiting), whose worker address takes one more;
    // another value stops the loop with EINVAL. h2 streams take the slots
    // past the connections', shared with HTTP/3's where a listener serves it,
    // so near the bound they have few or none, and a stream past them is
    // refused (REFUSED_STREAM, H3_REQUEST_REJECTED).
    max_conns: i64 = 16384,
    // The most TCP connections of a worker that its handler may mark (trust),
    // below max_conns; 0, the default, for none. With it, a marked connection
    // never gives way to a client at max_conns, and one that isn't does, busy or
    // not: first one that was answered, and then the oldest that's quiet or past
    // GUEST_MS. So the clients the handler doesn't know leave max_trusted places
    // alone, and none of them holds one of the others while more wait. A value
    // out of range stops the loop with EINVAL. HTTP/3 has no marks.
    max_trusted: i64 = 0,
    // Whether the handler gets REQUEST once a request's head is there, whatever
    // of its body has come, rather than wait for one that fits in the read
    // buffer: it can refuse before the body, and before 100 Continue. Its body
    // then comes as a longer one's does, in BODY and END, with Event.whole
    // false, unless all of it came with the head. Only for a handler given
    // state: a loop with any other stops with EINVAL.
    head_first: bool = false,
    // The longest request head. A worker's read buffer holds 16 KiB, or
    // max_head if that's longer (read_buffer). A body that fits in it with its
    // head goes to the handler whole; a longer one in pieces, or dropped as it
    // arrives.
    max_head: i64 = MAX_HEAD,
    // The longest body a request may have; a longer one is refused with 413.
    // 1 << 62 is no limit: no body reaches it (docs/api.md).
    max_body: i64 = MAX_BODY,
    // The longest request line, past which a request is refused with 414,
    // and the most header fields, past which with 431.
    max_line:   i64 = MAX_LINE,
    max_fields: i64 = MAX_FIELDS,
    // The most bytes of a body the handler answered without reading that
    // the connection drops to stay open; past them, it closes. After
    // drop_input, the most it reads and throws away before it stops reading.
    max_drain: i64 = MAX_BODY,
    // The most requests one connection may make, the last of which is
    // answered with Connection: close; 0 for no limit.
    max_requests: i64 = 0,
    // A worker's write buffer grows to hold any response whole. Past this
    // many bytes, the worker sends what it holds before it answers more: the
    // default takes the responses to a read's worth of pipelined requests, as
    // 16 TechEmpower responses are about 2 KB.
    write_buffer: i64 = 8192,
    // In milliseconds of the monotonic clock. A request head has request_ms
    // from its first byte to arrive whole. A body that comes in pieces has
    // body_ms between them, and a response write_ms to move on once the
    // client stops taking it. A connection gets 408 or is closed past them.
    // An idle keep-alive connection closes after idle_ms, and an h2 one
    // idle_ms after its streams last moved, whatever else it sends; an h2
    // stream that flow control holds for write_ms is reset, and an HTTP/3
    // one whose client holds its response so (h3_sweep). A refused
    // connection has linger_ms for the client to read the refusal and close,
    // and is reset once the client sends 64 KiB more (LINGER_BYTES).
    request_ms: i64 = 10000,
    body_ms:    i64 = 10000,
    write_ms:   i64 = 10000,
    idle_ms:    i64 = 60000,
    linger_ms:  i64 = 2000,
    // The Server field's value, or empty for no Server field, the default
    // (docs/decision-history.md, "No Server field by default").
    server: u8[..64] = "",
    // After stop, how long a loop goes on with the requests in progress
    // before it closes their connections and returns.
    grace_ms: i64 = 10000,
    // serve's ring: its submission entries, with four times as many
    // completions, and its provided buffers, which the kernel fills in
    // turn, a power of two of them. A receive that finds
    // none left ends its multishot request, which the loop queues again,
    // oldest first, once its ring will have a buffer free for it. The
    // loop gives each buffer back in the pass that takes it. io_uring takes
    // the buffers in ring order, so a worker commits every one of them
    // whatever its load; 64 served as fast as 256 and 1,024 (tasks 005 and
    // 065). A pass that queues more requests than the entries submits them
    // early, a system call more. The rings are kernel memory: 68 KiB a
    // worker at 512 entries, 132 KiB at 1,024, 516 KiB at 4,096.
    ring_entries:     i32 = 512,
    ring_buffers:     i32 = 64,
    ring_buffer_size: i32 = 4096,
    // On io_uring, whether connections are direct descriptors: slots in the
    // ring's file table, not the process's descriptor table, so a worker
    // holds past RLIMIT_NOFILE connections, adding a ring of that many slots
    // as each fills, up to 16. Reply.fd is then no descriptor for system
    // calls: http::peer works, through the address its accept kept. The
    // emulated ring ignores it.
    ring_direct: bool = false,
    // On io_uring, how long in microseconds a wait that would block holds
    // for more completions, up to a pass's 256, before the loop answers
    // those it has: one wake for many under load, for up to this much
    // latency. It never holds past the next timer. 0, the default, answers
    // the first completion at once.
    ring_batch_us: i32 = 0,
    // On Linux, serve's ring is the emulation over epoll it falls back to
    // where io_uring_setup fails, as in Docker's default seccomp profile: for
    // testing that fallback.
    emulate_ring: bool = false,
    // serve fails with call "io_uring" where it would emulate the ring:
    // where io_uring_setup fails on Linux, and always on macOS. Windows'
    // completion port is its own. So a run that meant to measure io_uring
    // can't end up on epoll unnoticed.
    require_ring: bool = false,
    // The bytes of responses a serve connection may have queued and not yet
    // sent, its send in flight's too. Past this, the loop stops reading from
    // it until the client takes what it was sent, as serve_epoll does when a
    // send would block. Below 1, serve fails with EINVAL.
    max_queued: i64 = 65536,
    // The bytes of memory that connections waiting on their clients may
    // reserve, for the kernel's buffers they hold (budget.goose): 0, the
    // default, is the smallest finite cgroup v2 memory.max on the process's
    // path, or no budget without one; a positive value is that many bytes,
    // or that limit if smaller; -1 is no budget. Each worker's share is
    // three quarters of it, less what the process holds as it starts, over
    // the workers, worked out once by run. A connection is charged 3 MiB
    // (BLOCKED_RESERVE) for blocked dynamic output, and an h2 one besides for
    // the bytes of its responses that wait for its client's windows, and of
    // its request bodies that wait for their handlers. When the
    // share is full, the connection charged longest is reset, or closed with
    // ring_direct, before an h2 one holds more. What
    // HTTP/3's clients hold counts against the same share, in bytes, and the
    // side with more than half gives way, a stalled connection first
    // (h3_make_room). A positive budget whose share is too small for one
    // charge stops the loop with call "memory_budget"; a cgroup limit that
    // small means no budget, with a warning on stderr. Under a budget, Linux
    // listeners get a 32 KiB SO_RCVBUF, which ends receive autotuning on their
    // connections, and a 16 KiB TCP_NOTSENT_LOWAT, so that what a client
    // doesn't read waits in the loop, where it's charged.
    memory_budget: i64 = 0,
    // On io_uring, about the most bytes an h2 connection answers before it
    // sends them: a burst of streams goes out in sends of about this many, as
    // long as the socket takes each whole. Over TLS, the frames are sealed
    // every 64 KiB on the way, while they are still in cache. 0, the
    // default, is 2 MiB over the workers, from 64 KiB to 1 MiB in whole 64
    // KiB pieces: 1 MiB up to 2 workers, 256 KiB at 8, and 64 KiB from 32.
    // A send costs more than its bytes, which few workers feel most, and a
    // pass and the socket buffers it fills compete for the cache that many
    // workers share. On serve_epoll, it bounds what a connection's new streams
    // and bodies add to the write buffer before the socket takes some.
    h2_pass: i64 = 0,
    // The most bytes serve_epoll reads from one connection in a turn before
    // it goes on to the others, so that a body arriving as fast as the worker
    // reads it doesn't hold up the worker's other connections; 0 for no
    // limit. Beside uploads, 16 KB kept tier C's reads at a p99 of 4 ms, where
    // no limit let them wait seconds (task 021).
    max_read: i64 = 16384,
    // Call the handler given state with DONE after each response, for an
    // access log.
    log: bool = false,
    // Answers that wait (later): each worker's box takes mail_slots replies
    // of up to mail_size bytes at once, and its timer table max_waiting
    // exchanges waiting at once, a cell added as each is first needed. With
    // either at 0, the default, the loop opens no box and later finds no
    // room to wait: a program that never waits pays nothing. mail_slots is a
    // power of two of at least 2; other values stop the loop with mail_open's
    // EINVAL.
    mail_slots:  i32 = 0,
    mail_size:   i32 = 256,
    max_waiting: i64 = 0,
}

// Why a loop stopped: the call that failed, and its error code, one of
// sys.goose's, with the port where a listener couldn't be opened, "listen" for
// TCP and "udp" for UDP. report writes it to stderr.
struct Error { call: const u8[:], code: i64, port: i32 = 0 }

// Spawns worker_count(cfg) workers, each the thread_fn W, which calls a loop,
// with its own copy of cfg and the values after cfg, up to two. Returns once
// every worker has returned.
//
//   http::run(cfg, worker);             // thread_fn worker(cfg: http::Config)
//   http::run(cfg, app, worker);        // thread_fn worker(cfg: http::Config, app: App)
//
// A program that chooses its loop at run time calls run once per choice:
//
//   if epoll { http::run(cfg, worker_epoll) } else { http::run(cfg, worker) }
fn run<W>(cfg: Config) { spawn_workers(cfg) { c => thread_spawn(W, c) }; }
fn run<W>(cfg: Config, a) { spawn_workers(cfg) { c => thread_spawn(W, c, a) }; }
fn run<W>(cfg: Config, a, b) { spawn_workers(cfg) { c => thread_spawn(W, c, a, b) }; }

// run's loop: SPAWN starts a worker with its Config and returns its id. The
// workers' share of Config.memory_budget is worked out once, before them.
fn spawn_workers<SPAWN>(cfg: Config) {
    var ids: i64[>..] = [];
    let n = worker_count(cfg);
    budget_share_set(resolve_budget(cfg, n));
    for i in n { ids.push(SPAWN(cfg)); }
    for id in ids { thread_wait(id); }
    budget_share_set(BUDGET_UNSET);
}

// The number of workers cfg asks for, which run spawns.
fn worker_count(cfg: Config) -> i64 {
    guard cfg.workers <= 0 else { return cfg.workers; }
    let n = net_default_workers();
    return if n > 0 { n } else { max(1, hardware_threads()) };
}

// The size of a worker's read buffer: 16 KiB, or cfg.max_head if that's
// longer. A request whose body fits with its head comes whole, so a 10 KB
// upload takes one call, while answer still refuses a head past max_head.
fn read_buffer(cfg: Config) -> i64 { max(cfg.max_head, 16384) }

// The port of cfg's listener k: Config.port's is 0, and Config.listeners[k - 1]'s
// k, which without a port of its own takes cfg.port.
fn listener_port(cfg: const Config&, k: i64) -> i32 {
    return if k > 0 && cfg.listeners[k - 1].port > 0 { cfg.listeners[k - 1].port } else { cfg.port };
}

// Where cfg.address says to listen: writes net_listen's address into addr, or
// with udp net_udp_open's, and returns the flags, with whether cfg.address is
// an address. An empty one is every IPv4 address for TCP, and for UDP IPv6's
// too: a QUIC client that resolves localhost to ::1 first doesn't fall back
// to 127.0.0.1, as a TCP client does when its connection is refused.
fn listen_address(cfg: const Config&, udp: bool, addr: u8[>..]&) -> i32, bool {
    let flags = REUSEPORT | (if udp { UDP } else { NONBLOCK });
    let text = cfg.address;
    if !udp && starts_with(text, "unix:") {
        addr.append(text[5..]);
        return flags | UNIX, addr.len > 0;
    }
    var host = text;
    if text.len >= 2 && text[0] == '[' && text[text.len - 1] == ']' { host = text[1..text.len - 1]; }
    if host.len == 0 {
        if udp { push_n(addr, 0, 16); }
        return flags, true;
    }
    let a, ok = address(host);
    addr.append(a.ip);
    return if cfg.ipv6_only { flags | V6ONLY } else { flags }, ok;
}

// Opens a worker's listener k where cfg says, or takes the one open_listeners
// opened. Returns its fd, or the error, for an address that isn't one or
// a listen that fails. Under a memory budget, which the worker takes first,
// its connections get SMALL_BUFFERS.
fn listen_on(cfg: const Config&, k: i64) -> i32, Error {
    var addr: u8[>..] = [];
    let flags, ok = listen_address(cfg, false, addr);
    guard ok else { return -1, Error { call: "address", code: EINVAL }; }
    let port = if flags & UNIX != 0 { 0 } else { listener_port(cfg, k) };
    let fd = net_listen(addr, port, cfg.backlog, if blocked_share >= 0 { flags | SMALL_BUFFERS } else { flags });
    guard fd >= 0 else { return -1, Error { call: "listen", code: -fd, port: port }; }
    return fd, Error { call: "", code: 0 };
}

// Opens the listeners of the worker_count(cfg) loops that run(cfg, ...) is to
// spawn, and the UDP sockets of those with h3, so that main learns of a port
// that can't be had before any worker starts. Each loop then takes its own in
// place of opening them; a client that connects meanwhile waits in the
// backlog. Returns an Error whose code is 0, or the one that failed, with
// nothing of cfg's left open: its call is "listen" for TCP and "udp" for UDP,
// and its port the port. A port must be free: another program listening there
// fails it with EADDRINUSE, a second copy of this one too, which would share
// the port if each loop opened its own. Once per port; programs with several
// Configs call it for each.
//
//   http::exit_on_error(http::open_listeners(cfg));
//   http::run(cfg, worker);
fn open_listeners(cfg: Config) -> Error {
    let none = Error { call: "", code: 0 };
    // The loops of a stopped process take nothing.
    guard stops() == 0 else { return none; }
    guard cfg.listeners.len == 0 || !starts_with(cfg.address, "unix:") else {
        return Error { call: "listeners", code: EINVAL };
    }
    let workers = worker_count(cfg);
    // As the loops will have it from run. The process only grows until then,
    // so a share that's too small now is too small there.
    let limit = budget_limit(cfg);
    let share, budgeted, small = budget_shares(cfg, limit, workers);
    guard budgeted.code == 0 else { return budgeted; }
    // Opens, or closes again, the sockets of group i: listener i / 2's for TCP,
    // and then for UDP, which only one with h3 has.
    fn group(i: i64, open: bool) -> Error {
        let k = i / 2;
        let udp = i % 2 == 1;
        guard !udp || (if k == 0 { cfg.h3 } else { cfg.listeners[k - 1].h3 }) else { return none; }
        var addr: u8[>..] = [];
        var flags, ok = listen_address(cfg, udp, addr);
        guard ok else { return Error { call: "address", code: EINVAL }; }
        if share >= 0 { flags = flags | SMALL_BUFFERS; }
        let port = if flags & UNIX != 0 { 0 } else { listener_port(cfg, k) };
        if !open {
            net_unprepare(addr, port, flags);
            return none;
        }
        let r = net_prepare(addr, port, cfg.backlog, flags, workers as i32);
        return if r < 0 { Error { call: if udp { "udp" } else { "listen" }, code: -r, port: port } } else { none };
    }
    for i in 2 * (cfg.listeners.len + 1) {
        let e = group(i, true);
        if e.code != 0 {
            for j in i { group(j, false); }
            return e;
        }
    }
    return none;
}

// Closes every socket open_listeners opened that no loop has taken, for a
// program that gives up before run, or runs fewer loops than worker_count
// says. Clients waiting there are reset.
fn close_listeners() { net_unprepare("", -1, 0); }

// A connection's states, in both loops.
let OPEN:     u8 = 0;   // answering requests
let CLOSING:  u8 = 1;   // sending what's left, then shutting down its side
let DRAINING: u8 = 2;   // shut down, and dropping what arrives until the client closes
// The most a DRAINING connection drops before it closes. It covers the rest
// of a request the client sent before it could see the refusal, such as a
// head past max_head. A client that keeps sending is reset instead, which
// frees its queued bytes: a full receive buffer on each of many lingering
// connections fills a memory cgroup with socket memory.
let LINGER_BYTES: i64 = 65536;
let PREFACE:      u8  = 3; // opened with HTTP/2's preface: the loop hands it to h2_answer

// What a handler given to serve(cfg, fresh) or serve_epoll(cfg, fresh) is
// called for: Event.kind.
let REQUEST: u8 = 0;    // a request's head, and its body if it came whole
let BODY:    u8 = 1;    // the next piece of a body that didn't come whole
let END:     u8 = 2;    // the end of that body
let MORE:    u8 = 3;    // room for more of a response begun with begin, once the body has ended
// The connection closed, or the loop stopped, while the handler was owed
// another call: its response begun and not ended, or its body not read to the
// end. The handler releases what its state holds, as a file (close_body);
// what it writes goes nowhere.
let CLOSED: u8 = 4;
// With Config.log, the response is whole in the write buffer: Event.status,
// sent, and ms say how it went, and Reply.fd gives the peer. req is the
// request's head when its response was whole at REQUEST, and empty
// otherwise; the state is still the request's. A response cut short by a
// close gets CLOSED instead, as does an upgraded connection, and a request
// the loop refused before REQUEST gets neither.
let DONE: u8 = 5;
// An exchange that later made wait got a message at its address: its bytes
// in data, valid until the handler returns, and its tag. req is empty: the
// handler keeps in its state what of the request it needs. The handler
// answers, sends more of an open response, or calls later again; a handler
// that does none of these gets 500, as at REQUEST.
let WAKE: u8 = 6;
// later's time limit passed first. As WAKE otherwise.
let TIMEOUT: u8 = 7;
// after_drain's output reached the socket. The exchange's mailbox wait, if
// any, remains armed. CLOSED replaces this event if the connection fails.
let DRAINED: u8 = 8;
// Mail to the worker's own address (worker_address): ev.data and ev.tag are
// what was sent, and the call belongs to no exchange.
let WORKER: u8 = 9;
// A message came to the address later_reply returned, rather than to the
// exchange's own: as WAKE otherwise.
let REPLY: u8 = 10;
// The worker's loop started: once per loop, before the handler sees any
// connection or request, with worker_address() valid in a loop with a box,
// so that the worker can tell a lane where it is before any request. As
// WORKER otherwise, with no bytes and tag 0.
let STARTED: u8 = 11;
// No event, for answer's wake.
let NO_EVENT: u8 = 255;

struct Event {
    kind: u8,
    // REQUEST's parsed head. Its slices point into the read buffer, and last
    // until the handler returns. A reference, so that the request isn't
    // copied for each call: about 20 instructions per request.
    req: const Request&,
    // REQUEST's body, when whole; BODY's piece, decoded if chunked.
    data: const u8[:],
    // REQUEST's data is the whole body, as a body that fits in the read buffer
    // with its head always is, and no BODY or END follows.
    whole: bool,
    // The trailer fields of a chunked body (RFC 9112 §7.1.2), at END, or at
    // REQUEST when whole: field lines, each ending in CRLF, that field_in
    // finds a field in. A handler that reads one lets the sender know it may
    // send them with its TE field.
    trailers: const u8[:],
    // DONE's status, as start, begin, or a refusal of the loop's gave it, and
    // CLOSED's, that of the refusal the loop wrote in the handler's place for
    // the exchange (400, 408, 413, 500), or 0 when it wrote none; the
    // bytes of the response, head included, written to the write buffer; and
    // the milliseconds of the loop's clock from the read that brought the
    // head's first byte.
    status: i32 = 0,
    sent:   i64 = 0,
    ms:     i64 = 0,
    // WAKE's and REPLY's tag, as the sender gave it, and TIMEOUT's, 0.
    tag: i32 = 0,
}

// Makes the exchange wait, after this call to the handler, for a message to
// its address, which this returns, for at most ms milliseconds: then the
// handler is called with WAKE or TIMEOUT. At REQUEST or WAKE it holds back
// the response; at MORE, or after begin, it pauses an open response, for
// Server-Sent Events and long polling. While an exchange waits, the requests
// pipelined behind it wait in the read buffer, and the loop stops reading
// once that's full. After an upgrade, the client's bytes still come as BODY
// while the exchange waits; a later at BODY starts the time limit again, and
// end stops the wait. The address is the same for each call in one exchange,
// and a message to it after the exchange has ended, or once the connection
// has closed, makes a send return STALE; messages already in flight may be
// dropped. A call that writes a whole response doesn't wait,
// so a handler that can't hand the work on answers instead, as below. Only
// the handler given state gets WAKE and TIMEOUT.
//
// The wait's timer is booked here. With no room for it, no box
// (Config.mail_slots) or Config.max_waiting exchanges waiting already, the
// exchange doesn't wait: out.stream.waiting is false, and the
// address returned takes no message. The handler answers then, as one that
// can't hand its work on does; one that answers nothing gets 500, and an open
// response that neither sends nor waits at MORE closes. A later while the
// exchange waits already, as a second in one call or one at BODY, keeps what
// hold_input or take_input asked.
//
//   let reply = http::later(out, 5000);
//   guard out.stream.waiting && http::mail_send(worker, JOB, job_with(reply)) == http::SENT
//   else { http::respond(out, 503, "text/plain", ""); return; }
fn later(out: Reply, ms: i64) -> MailAddress {
    let s .= out.stream;
    guard s.timer.slot != OVER else {
        s.waiting = false;
        return MailAddress { .. };
    }
    let held = s.waiting && s.wait_ms < 0;
    let limit = max(ms, 0);
    // The clock counts whole microseconds down: the extra one keeps the wait
    // from ending early. A timer the exchange holds, as one still due at WAKE,
    // gives way to this one, so a wait asked again finds room.
    cancel(wait_timers, s.timer);
    s.timer = if s.later.box.slot >= 0 { arm(wait_timers, s.later.key, timer_clock() + 1 + limit * 1000) } else { Handle { .. } };
    s.waiting = s.timer.slot >= 0;
    guard s.waiting else { return MailAddress { .. }; }
    s.wait_ms = if held { -1 - limit } else { limit };
    if !s.live {
        s.live = true;
        mail_mark(Box { handle: s.later.box }, s.later.key, true);
    }
    return s.later;
}

// later, but the address returned is one of the wait's own, which a message
// to the exchange's address can't be taken for: mail to it comes as REPLY,
// and mail to the exchange's still as WAKE. A handler that hands a job on
// gives the job this address, so a wake that comes meanwhile, as a
// publisher's, isn't the job's reply. The address stays live while the
// exchange waits, through WAKE and REPLY while the handler calls later again,
// so a reply can go in pieces, and a wait asked again after a WAKE keeps
// waiting for it. TIMEOUT, the end of the wait, or the next later_reply makes
// it stale, so a reply too late for its wait returns STALE rather than reach
// the next. With no room to wait, as later.
//
//   let reply = http::later_reply(out, 5000);
//   guard out.stream.waiting && http::lane_send_value(lane, JOB, job_with(reply)) == http::SENT
//   else { http::respond(out, 503, "text/plain", ""); return; }
fn later_reply(out: Reply, ms: i64) -> MailAddress {
    let s .= out.stream;
    later(out, ms);
    guard s.waiting else { return MailAddress { .. }; }
    s.reply = later_draw(later_slot(s.later.key)) | REPLY_BIT;
    mail_mark(Box { handle: s.later.box }, s.reply, true);
    return MailAddress { box: s.later.box, key: s.reply };
}

// Waits again until the time limit the wait was booked with, to the
// microsecond: for a handler woken by a WAKE or REPLY that wasn't what it
// waited for, as later_reply's handler by a publisher's wake, which keeps the
// limit rather than extend it. Its timer stays booked through those calls. As
// later otherwise, and with the same address: later_reply's stays live. An
// exchange whose limit has passed, whether or not its TIMEOUT has come yet,
// or that hasn't waited, finds no room: out.stream.waiting is false, and the
// address takes no message.
fn wait_on(out: Reply) -> MailAddress {
    let s .= out.stream;
    let t = s.timer;
    guard s.later.box.slot >= 0 && armed(wait_timers, t) && wait_timers.cells[t.slot].at > timer_clock() else {
        s.waiting = false;
        // The wait's timer, sockets, and reply go back now, not as the call
        // returns (retire): a wait the handler starts next in the call would
        // keep them. The exchange's address stays live until then, as at WAKE.
        if s.live {
            drop_timer(s);
            net_disarm(s.later.key);
            forget_reply(s);
        }
        return MailAddress { .. };
    }
    // A fresh wait holds the input as a wait does by default.
    if !s.waiting && s.wait_ms < 0 { s.wait_ms = -1 - s.wait_ms; }
    s.waiting = true;
    if !s.live {
        s.live = true;
        mail_mark(Box { handle: s.later.box }, s.later.key, true);
    }
    return s.later;
}

// The timer table of the calling thread's loop, which later books waits in:
// the loop resets it as it starts, to Config.max_waiting cells when it has a
// box, and none otherwise (timer_reset, since a loop's references, as h3's,
// keep a global from shrinking).
var wait_timers = timer_table(0);

// Holds the client's bytes back while the exchange waits, until the wait
// ends: an upgraded exchange's, which a wait otherwise takes, and a request
// body that a wait takes (take_input), which it pauses. A proxy whose
// upstream can't take more stops reading its client on HTTP/1.1, and the
// client's sends then wait on the socket; on h2 and HTTP/3 the stream's
// window bounds what's held. Call after later or wait_socket in the same
// call, or in any call while the wait stands, as at BODY; in one call the last of
// hold_input and take_input counts. The next wait takes an upgraded
// exchange's bytes again, and holds a body, unless asked otherwise. On
// HTTP/1.1 the piece that ends a Content-Length body is still followed by
// END; on h2 the DATA held comes as one BODY, and on HTTP/3 in pieces of at
// most H3_BODY_MAX, each of which may hold the next. Does nothing when the
// exchange doesn't wait.
fn hold_input(out: Reply) {
    let s .= out.stream;
    if s.waiting && (s.wait_ms >= 0) == raw(s) { s.wait_ms = -1 - s.wait_ms; }
}

// Keeps a request's body coming while its exchange waits, until the wait
// ends: its pieces as BODY, then END. A proxy that
// sends an upload on to its upstream waits for the upstream's answer and
// for room to send, and hears an answer that comes before the upload has
// ended. The wait ends as any does, and on HTTP/1.1 the next request waits
// for its end. Call after later or wait_socket in the same call; the next
// wait holds the body again, unless asked to take it too, and hold_input
// holds it again within the wait. Does nothing when the exchange doesn't
// wait, or is upgraded.
fn take_input(out: Reply) {
    let s .= out.stream;
    if s.waiting && s.wait_ms >= 0 && !raw(s) { s.wait_ms = -1 - s.wait_ms; }
}

// Gives up the rest of the request's body, at once, whatever the response's
// state, so that a response can go out before an upload ends: no BODY or END
// comes after this call, what arrives of the body is thrown away unread, and
// MORE comes as the connection has room, waiting or not on the body. On
// HTTP/1.x the connection closes after this response, whenever the call
// comes; call it before start or begin, so that the head says Connection:
// close. Past Config.max_drain bytes thrown away, the loop stops reading
// the client, and the response goes on. On HTTP/2 the client's DATA is
// thrown away as flow control lets it come, and the stream is reset with
// NO_ERROR after the response. On HTTP/3 it's told to stop at once, with
// STOP_SENDING of H3_NO_ERROR, and goes on taking the response.
fn drop_input(out: Reply) {
    out.stream.dropped = true;
    if out.minor != H2_MINOR { out.keep_alive = false; }
}

// Makes s's addresses stale, and gives back its timer and its sockets, once
// its exchange no longer waits, however the wait ended, as at a wait_on past
// the limit: io_uring's poll of a socket wait_socket armed would hold the
// socket open after the handler hangs it up, and wake the exchange's next
// wait. The keys stay live through WAKE and REPLY until the handler
// returns, so a sender of a reply in pieces doesn't find them stale between
// one piece and the handler's next later; after an upgrade, the exchange's
// through TIMEOUT too.
fn retire(s: Stream&) {
    guard s.live && !s.waiting else { return; }
    s.live = false;
    mail_mark(Box { handle: s.later.box }, s.later.key, false);
    drop_timer(s);
    net_disarm(s.later.key);
    forget_reply(s);
}

// Cancels s's timer, if it's booked, and forgets its handle: one kept would
// match the cell again once its generation came round, 2^32 - 1 reuses on,
// as another exchange's timer.
fn drop_timer(s: Stream&) {
    cancel(wait_timers, s.timer);
    s.timer = Handle { .. };
}

// Stream.timer's slot for a call at CLOSED or DONE, after which nothing
// would end a wait or give back its timer: later then finds no room, and the
// exchange's address stays as it was, for a handler's table of exchanges.
let OVER: i32 = -2;

// The reply for a framework's own call to a handler with CLOSED or DONE,
// from out, the reply it holds: what the call writes goes to sink and keep,
// and its stream is st, a copy of out's with the timer OVER, so out's
// exchange stays as it was. The copy isn't live, or a wait_on there would
// give back the exchange's timer, sockets, and reply, and isn't direct, or a
// send_file there would hand it a file that no loop closes.
fn closed_reply(out: const Reply&, sink: u8[>..]&, keep: bool&, st: Stream&) -> Reply {
    keep = out.keep_alive;
    st = out.stream;
    st.timer = Handle { slot: OVER, gen: 0 };
    st.live = false;
    st.direct = false;
    return Reply { buf: sink, common: "", keep_alive: keep, minor: out.minor, head: out.head, stream: st, fd: out.fd };
}

// Makes later_reply's address stale: at TIMEOUT, which ends what it waited
// for, and once the exchange no longer waits.
fn forget_reply(s: Stream&) {
    guard s.reply != 0 else { return; }
    mail_mark(Box { handle: s.later.box }, s.reply, false);
    s.reply = 0;
}

// A Later's key: the slot of its live entry in the loop's box, a
// connection's or, past them, an h2 stream's (h2_key), and past those an
// HTTP/3 stream's (h3_first), and below it the slot's next number
// (later_draw), so a message for an exchange that has ended matches none that
// waits in the slot until the slot's numbers come round again. Each HTTP/1.x
// request and h2 or HTTP/3 stream draws one, and so does
// each later_reply that waits, in a loop with a box. The key stays the
// exchange's while it lasts, so a worker's exchanges at once have keys
// apart. The rings find a key's armed sockets by its slot, with the same
// shift (shim/uring.c's UR_KEY_SLOT). A slot has two live entries in the
// box, which takes a key's entry from the bits above 43: the exchange's, and
// with REPLY_BIT, later_reply's.
fn later_base(slot: i64) -> u64 { (slot as u64) << 44 }
fn later_slot(key: u64) -> i64 { (key >> 44) as i64 }
let SLOT_BITS: u64 = 0xFFFFF00000000000;
let REPLY_BIT: u64 = 1 << 43;
let KEY_SHIFT: i32 = 43;

// Each slot's last number, 0 for none yet: a connection's by its index, an
// h2 stream's by its index in the stream pool, past h2_first, and an HTTP/3
// stream's by its index in the worker's, past h3_first. They grow
// as a loop with a box reaches a slot, and a slot keeps its number through
// closes, so traffic in other slots and the order of closes can't bring a
// slot's numbers round sooner (decisions, "Each slot counts its own exchange
// and reply keys").
var h1_numbers: u64[>..] = [];
var h2_numbers: u64[>..] = [];
var h3_numbers: u64[>..] = [];
var h2_first:   i64      = 1 << 20;
var h3_first:   i64      = 1 << 20;
// The HTTP/3 streams that have a slot, which open_waiting sets.
var h3_keys: i64 = 1 << 20;

// Slot's next key. Numbers run from SOCKET_KEYS, so that wait_socket takes
// slot 0's keys, to REPLY_BIT - 1, and then again: a slot's number repeats
// after 2^43 - 2^20 draws in that slot.
fn later_draw(slot: i64) -> u64 {
    let n = if slot < h2_first { next_number(h1_numbers, slot) }
            else if slot < h3_first { next_number(h2_numbers, slot - h2_first) }
            else { next_number(h3_numbers, slot - h3_first) };
    return later_base(slot) | n;
}
fn next_number(ns: u64[>..]&, i: i64) -> u64 {
    while ns.len <= i { ns.push(0); }
    let n = ns[i];
    ns[i] = if n == 0 || n == REPLY_BIT - 1 { SOCKET_KEYS } else { n + 1 };
    return ns[i];
}

// Whether connection c's exchange waits for a message to key.
fn waits_for(c, key: u64) -> bool {
    return c.fd >= 0 && c.state == OPEN && mail_kind(c.x.stream, key) != NO_EVENT;
}

// What a message to key is to s's exchange: WAKE for one to its address,
// REPLY for one to later_reply's while that's live, and NO_EVENT for any
// other, as one queued before its wait ended, which the box no longer
// refuses once it's queued.
fn mail_kind(s: const Stream&, key: u64) -> u8 {
    guard s.waiting else { return NO_EVENT; }
    return if key == s.later.key { WAKE } else if key == s.reply && key != 0 { REPLY } else { NO_EVENT };
}

// Whether exchange x waits with the bytes after it held back. An upgraded
// one's go on to the handler as BODY while it waits, unless its wait holds
// them (hold_input); a request body still to come waits, unless the wait
// takes it (take_input), which the sign of wait_ms says. Once the body has
// ended, what follows is the next request's, which waits. A dropped body's
// bytes (drop_input) are thrown away, waiting or not.
// Inline: as a call it cost io_uring 10 instructions a request sent alone.
inline fn holds_input(x) -> bool {
    return x.stream.waiting && (x.body == BodyReader.None ||
                                x.body != BodyReader.Discard && (x.body == BodyReader.Raw) == (x.stream.wait_ms < 0));
}

// Whether stream s, of h2 or HTTP/3, waits with its body's pieces held back:
// unless its wait takes them (take_input). Neither is upgraded.
inline fn holds_body(s: const Stream&) -> bool { return s.waiting && s.wait_ms >= 0; }

// The box of a loop with cfg, on a waker that ends the loop's wait, which the
// box then owns: none when cfg asks for no waiting, and then the loop closes
// the waker itself. An error for a box that can't open. The loop's timer
// table has cfg.max_waiting cells with a box, and none without.
fn open_waiting(cfg: const Config&, waker: i64) -> Box, Error {
    // A key's slot has 20 bits, so that live exchanges' keys differ: the
    // connections' slots, and with a box the worker's past them. None would
    // accept no connection.
    let boxed = cfg.mail_slots > 0 && cfg.max_waiting > 0;
    guard cfg.max_conns > 0 && cfg.max_conns <= (1 << 20) - (if boxed { 1 } else { 0 }) else {
        return Box { .. }, Error { call: "max_conns", code: EINVAL };
    }
    guard cfg.max_trusted >= 0 && cfg.max_trusted < cfg.max_conns else {
        return Box { .. }, Error { call: "max_trusted", code: EINVAL };
    }
    trusted_most = cfg.max_trusted;
    trusted_n = 0;
    guest_turns_n = 0;
    for &noted in guest_noted { noted = false; }
    // Marks of a loop that ran before on this thread have ended.
    for &at in guests { at = 0; }
    h3_keys = h3_live_keys(cfg);
    h3_first = if h3_keys > 0 { cfg.max_conns + 1 + h2_live_keys(cfg) } else { 1 << 20 };
    guard boxed else { return Box { .. }, Error { call: "", code: 0 }; }
    // Two keys for each connection's slot (later_base), the worker's own past
    // them, each h2 stream's past that, and each HTTP/3 stream's last.
    let keys = 2 * (cfg.max_conns + 1 + h2_live_keys(cfg) + h3_keys);
    let b, err = mail_open(cfg.mail_slots, cfg.mail_size, waker, keys as i32, KEY_SHIFT);
    if err.code == 0 {
        h2_first = cfg.max_conns + 1;
        mail_mark(b, worker_key(cfg), true);
        wake_box = b.handle;
        worker_to = MailAddress { box: b.handle, key: worker_key(cfg) };
    }
    return b, err;
}

// The slots past the connections' and the worker's, for the streams' keys.
fn stream_slots(cfg: const Config&) -> i64 { max((1 << 20) - 1 - cfg.max_conns, 0) }

// The streams an HTTP/3 connection may hold in the worker's pool at once: a
// client's requests, its unidirectional streams, and this side's own.
let H3_POOLED = 128 + 8 + 1;

// The slots HTTP/3's streams have, where a listener serves it: one for each
// that its connections may hold at once, as far as h2 leaves them, or half of
// stream_slots.
fn h3_live_keys(cfg: const Config&) -> i64 {
    var serves = cfg.h3;
    for l in cfg.listeners { serves = serves || l.h3; }
    guard serves else { return 0; }
    let left = stream_slots(cfg);
    return min(cfg.max_conns * H3_POOLED, max(left - h2_wanted_keys(cfg), left / 2));
}

// The worker's key in its loop's box: the slot past every connection's.
fn worker_key(cfg: const Config&) -> u64 { (cfg.max_conns as u64) << 44 }

// A loop's own box and address, in its thread, and the wakes its handlers
// asked for: woken[..woken_n] holds pairs of an exchange's key and a tag. It
// has a fixed capacity, so a program that never wakes reserves no data stack
// for it, and the loop never shrinks it, only woken_n: a loop that holds
// references, as h3's does, may not shrink a global (§5.1).
let WAKES = 1024;
var wake_box = Handle { .. };
var worker_to = MailAddress { .. };
var woken: u64[..WAKES] = [];
var woken_n = 0;

fn woken_put(v: u64) {
    if woken_n < woken.len { woken[woken_n] = v; } else { woken.push(v); }
    woken_n++;
}

// Calls F with each wake asked so far, a key and a tag, and keeps those
// asked meanwhile for the next call.
fn wake_all<F>() {
    guard woken_n > 0 else { return; }
    let asked = woken_n;
    for k in asked / 2 { F(woken[2 * k], woken[2 * k + 1] as! u32 as i32); }
    let more = woken_n - asked;
    for k in more { woken[k] = woken[asked + k]; }
    woken_n = more;
}

// The address of the calling handler's worker itself, for as long as its loop
// runs: mail to it calls the handler with WORKER, the message's tag and bytes,
// a copy of fresh for that call, and a reply that sends nothing. A publisher can then address a worker without picking one of its
// exchanges. Outside a loop, or in one with no box (Config.mail_slots or
// max_waiting 0), it's an address every send finds STALE.
fn worker_address() -> MailAddress { worker_to }

// The client connections the calling worker's loop holds, HTTP/1.x, h2, and
// HTTP/3 alike, in its handler at WORKER and STARTED; -1 elsewhere.
fn open_connections() -> i64 { held_conns }

var held_conns: i64 = -1;

// Wakes the exchange that waits at to with tag and no bytes, as
// mail_send(to, tag, "") does. From the worker whose box to is, it takes no
// slot: the loop calls the exchange once the call that asked returns, right
// after the worker's mail, or at the end of a pass of events. Past WAKES / 2
// wakes waiting, and from another thread, it's mail_send. Returns SENT, or
// STALE for an exchange that doesn't wait; otherwise what mail_send returns.
fn wake(to: MailAddress, tag: i32) -> i32 {
    guard to.box.slot >= 0 && key_of(to.box) == key_of(wake_box) && woken_n + 2 <= WAKES else {
        return mail_send(to, tag, "");
    }
    guard mail_live(to) else { return STALE; }
    woken_put(to.key);
    woken_put(tag as! u32);
    return SENT;
}

// mail_open_code (mail.goose), with its error as an Error.
fn mail_open(slots: i32, size: i32, waker: i64 = 0, live_keys: i32 = 0, key_shift: i32 = 0) -> Box, Error {
    let b, k = mail_open_code(slots, size, waker, live_keys, key_shift);
    return b, Error { call: "mail_open", code: -k };
}

// Closes a loop's box, or its waker when it has none, after unlisting the
// waker for stop.
fn close_waiting(b: Box, waker: i64) {
    wake_box = Handle { .. };
    worker_to = MailAddress { .. };
    woken_n = 0;
    net_stop_unwatch(waker);
    if b.handle.slot >= 0 { mail_close(b); } else { net_waker_close(waker); }
}

// Takes out of keys the first n, those a pass took before its calls added
// more.
fn drop_first(keys: u64[>..]&, n: i64) {
    let rest = keys.len - n;
    for k in rest { keys[k] = keys[n + k]; }
    keys.resize(rest, 0);
}

// The clock the waits' timers fall due by: the precise monotonic one, in
// microseconds.
fn timer_clock() -> i64 { clock_ns() / 1000 }

// The wait for the loop's next pass, in microseconds: up to a second, and no
// later than the next timer, by the clock read now, so that the pass's work
// so far doesn't make the wait overshoot.
fn wait_for(timers: const Timers&) -> i64 {
    let due, any = next_due(timers);
    guard any else { return 1000000; }
    return min(max(due - timer_clock(), 0), 1000000);
}

// A request whose exchange outlasts the handler's REQUEST call: what of its
// body is still to come, what its response needs, and the handler's state.
// Each connection's slot holds one.
struct Exchange<S> {
    body:       BodyReader = BodyReader.None,
    skip:       bool,  // drop the rest of the body: the response is done without it
    taken:      i64,    // body bytes so far, or dropped since skip, if chunked, or since DRAINING; Discard's thrown away
    answered:   bool,   // the handler's response is whole
    continued:  bool,   // 100 Continue went out for the request in the read buffer
    expect:     bool,   // the client asked for 100 Continue
    keep_alive: bool,
    head:       bool,
    minor:      i32,
    served:     i64,    // requests on this connection so far
    since:      i64,    // when the first byte the read buffer holds arrived; the loops set it
    began:      i64,    // since, at the request's head
    sent:       i64,    // the response's bytes so far
    stream:     Stream,
    state:      S,
}

// Calls H with kind, WORKER for mail to the worker's own address
// (worker_address) or STARTED, with a copy of fresh and a reply that sends
// nothing, and the loop's open connections for open_connections. Its own
// locals, so a loop whose program never mails its worker holds no state or
// buffer for it.
fn call_worker<S, H>(fresh: const S&, kind: u8, tag: i32, bytes: const u8[:], open: i64) {
    var state = fresh;
    var sink: u8[>..] = [];
    var stream = Stream { .. };
    var keep = false;
    let none = Request { .. };
    held_conns = open;
    H(Event { kind: kind, req: none, data: bytes, whole: false, trailers: "", tag: tag }, &state,
      Reply { buf: sink, common: "", keep_alive: keep, minor: 1, head: false, stream: stream });
    held_conns = -1;
}

// Calls H with CLOSED for c's exchange, if it was owed another call. The
// slot's number stays as it is: the next connection's first request draws
// the one after.
fn abandon<H, C>(c: C&) {
    let x .= c.x;
    let owed = x.stream.open || x.stream.waiting || (!x.skip && x.body != BodyReader.None);
    x.stream.waiting = false;
    retire(x.stream);
    guard owed else { return; }
    var sink: u8[>..] = [];
    let none = Request { .. };
    // Owed and answered, with the body not skipped, is a refusal the loop
    // wrote, which set the status (fail, and the sweep's 408): a handler's
    // answer skips the rest of the body.
    let loops = if x.answered && !x.skip { x.stream.status } else { 0 };
    x.stream.timer = Handle { slot: OVER, gen: 0 };
    H(Event { kind: CLOSED, req: none, data: "", whole: false, trailers: "", status: loops }, &x.state,
      Reply { buf: sink, common: "", keep_alive: x.keep_alive, minor: x.minor, head: x.head, stream: x.stream,
            fd: c.fd });
    x.stream.timer = Handle { .. };
    x.stream.open = false;
    x.body = BodyReader.None;
}

// The interim response a client that sent Expect: 100-continue waits for.
let INTERIM = "HTTP/1.1 100 Continue\r\n\r\n";

// Answers the requests in rbuf[..rlen] for connection c with the handler H,
// into wbuf, and moves the rest of rbuf to its front. rbuf's length is the
// longest head it takes. A request's state starts as fresh, and while
// stopping, its response closes the connection. Before a
// request, a piece of a body, or a MORE call, if wbuf holds
// cfg.write_buffer bytes or more, with the shared ranges deferred into it
// before a piece or a MORE, it calls ROOM(), which empties wbuf and
// returns true, or returns false to stop there. Returns the bytes left in
// rbuf, the number of calls to H, and whether ROOM, or a file for the loop
// to send (Stream.direct), stopped it. A refused
// request, or a response that doesn't keep the connection open, leaves c
// CLOSING and rbuf empty; HTTP/2's preface leaves c PREFACE and rbuf as it
// was. wake, unless its kind is NO_EVENT, is a WAKE or
// TIMEOUT for c's exchange, which stopped waiting, for H before the rest. It
// does nothing while c's exchange waits, and stops when it starts to, unless
// the exchange is upgraded (holds_input). A dropped body's bytes
// (drop_input) are thrown away, and counted in c.x.taken: then
// DISCARDED(used), used once they reach cfg.max_drain, which a loop takes to
// stop reading c, returns whether output may go on now.
fn answer<S, H, DISCARDED, ROOM, C>(c: C&, rbuf: u8[:], rlen: i64, wbuf: u8[>..]&, common: const u8[:],
                         cfg: const Config&, fresh: const S&, stopping: bool, now: i64,
                         wake: const Event&) -> i64, i64, bool {
    var off = 0;
    var done = 0;
    var full = false;
    let x .= c.x;
    // The req of the events after REQUEST.
    let gone = Request { .. };
    // Read once per call: gcc can't tell an append to wbuf from a write to
    // cfg, so a field of cfg read per request is a load per request. Read
    // there, these cost 10-15 instructions per request.
    let max_head = cfg.max_head;
    let max_body = cfg.max_body;
    let max_line = cfg.max_line;
    let max_fields = cfg.max_fields;
    let write_buffer = cfg.write_buffer;
    let max_requests = cfg.max_requests;
    let log = cfg.log;
    let guarded = cfg.max_trusted > 0;

    // Sends what wbuf holds, and closes.
    fn close() {
        c.state = CLOSING;
        off = rlen;
        if guarded { guest_turn(x.stream.place); }
    }

    // Refuses with status a request whose handler wasn't called, and closes.
    // Its head ends the mark.
    fn turn_down(status: i32) {
        if guarded { guest_unmark(x.stream.place, now); }
        refuse(wbuf, status, common);
        close();
    }

    // Calls H with DONE for the request in x, whose response of sent bytes
    // ended with status. Its writes go nowhere.
    fn log_done(head: const Request&, status: i32, sent: i64, began: i64) {
        var sink: u8[>..] = [];
        var keep = x.keep_alive;
        var st = x.stream;
        st.timer = Handle { slot: OVER, gen: 0 };
        H(Event { kind: DONE, req: head, data: "", whole: false, trailers: "", status: status, sent: sent,
                  ms: now - began }, &x.state,
          Reply { buf: sink, common: "", keep_alive: keep, minor: x.minor, head: x.head, stream: st, fd: c.fd });
    }

    // Refuses the request with status, unless its response has begun, and
    // closes.
    fn fail(status: i32) {
        // A body refused while a wait takes it: the closing connection
        // waits no more, or serve_epoll's sweep would keep it.
        if x.stream.waiting { unwait(); }
        if !x.answered && !x.stream.open {
            let before = wbuf.len;
            refuse(wbuf, status, common);
            refused(x, status);
            if log { log_done(gone, status, x.sent + wbuf.len - before, x.began); }
        }
        close();
    }

    // A call that both waited and wrote a whole response, or ended one,
    // doesn't wait. Its timer and sockets go back now (retire), so that
    // another exchange's wait in this pass can have the timer.
    fn unwait() {
        x.stream.waiting = false;
        retire(x.stream);
    }

    // Calls H for ev on the request in x. Returns whether it wrote anything.
    fn call(ev: Event) -> bool {
        let before = wbuf.len;
        let was_open = x.stream.open;
        // &x.state: a block given x.state gets a copy, and loses what it
        // writes there (docs/goose-findings.md).
        H(ev, &x.state, Reply { buf: wbuf, common: common, keep_alive: x.keep_alive, minor: x.minor,
                               head: x.head, stream: x.stream, fd: c.fd });
        done++;
        let wrote = wbuf.len > before;
        // An end after an upgrade, or of a response that ends with the
        // connection, writes nothing.
        if (wrote || was_open) && x.stream.waiting && !x.stream.open { unwait(); }
        retire(x.stream);
        x.sent += wbuf.len - before;
        if x.stream.file >= 0 { x.sent += x.stream.file_left; }
        if !x.answered && !x.stream.open && (wrote || was_open) {
            x.answered = true;
            if guarded { guest_turn(x.stream.place); }
            if log { log_done(gone, x.stream.status, x.sent, x.began); }
        }
        return wrote;
    }

    // Moves the request in x on after a call to H. False when the connection
    // closes, or the exchange waits with its input held back.
    fn settle() -> bool {
        // A body still coming that the handler dropped (drop_input): what
        // rbuf holds of it is thrown away now, counted, and the rest as it
        // comes, until the connection closes after the response.
        if x.body != BodyReader.None && x.stream.dropped && x.body != BodyReader.Raw && x.body != BodyReader.Discard {
            x.body = BodyReader.Discard;
            x.skip = true;
            x.taken = rlen - off;
            off = rlen;
        }
        if holds_input(x) { return false; }
        if x.body == BodyReader.None {
            if x.stream.open { return true; }
            if !x.answered {
                fail(500);
                return false;
            }
            x.continued = false;
            if !x.keep_alive || stopping {
                close();
                return false;
            }
            return true;
        }
        if x.body == BodyReader.Discard {
            if x.stream.waiting || x.stream.open { return true; }
            if !x.answered {
                fail(500);
                return false;
            }
            close();
            return false;
        }
        if x.answered && !x.skip {
            // Answered before the body ended: the rest is dropped, unless the
            // client still waits for 100 Continue, or the rest is longer than
            // cfg.max_drain. Then the connection closes.
            x.skip = true;
            x.taken = 0;
            let long = match x.body { Length l => l.left > cfg.max_drain, _ => false };
            if (x.expect && !x.continued) || !x.keep_alive || long {
                close();
                return false;
            }
        }
        return true;
    }

    var go = !holds_input(x);
    if wake.kind != NO_EVENT {
        call(wake);
        // An upgrade answered at the wake, as a proxy answers once its
        // upstream has: the client's bytes come as BODY from here on. Only
        // after the request's body, whose framing and limit still hold.
        if raw(x.stream) && x.body == BodyReader.None { x.body = BodyReader.Raw; }
        go = settle();
    }
    while go {
        // A file the loop sends itself goes out before anything after it.
        if x.stream.file >= 0 {
            full = true;
            break;
        }
        if x.body != BodyReader.None {
            if x.body == BodyReader.Discard {
                x.taken += rlen - off;
                off = rlen;
                guard DISCARDED(x.taken >= cfg.max_drain) && x.stream.open && !x.stream.waiting else { break; }
                // The response goes on as one whose body has ended does, below.
                if wbuf.len + shared_pending() >= write_buffer && !ROOM() {
                    full = true;
                    break;
                }
                x.stream.moved = false;
                if !call(Event { kind: MORE, req: gone, data: "", whole: false, trailers: "" }) && !x.stream.moved &&
                   x.stream.open && !x.stream.waiting {
                    close();
                    break;
                }
                guard settle() else { break; }
                continue;
            }
            guard off < rlen else { break; }
            // Ranges send_shared deferred count as written: only an upgraded exchange,
            // which takes BODY and MORE but no new request, defers them.
            if wbuf.len + shared_pending() >= write_buffer && !ROOM() {
                full = true;
                break;
            }
            let chunked = match x.body { ChunkSize, ChunkData, ChunkEnd, ChunkTrailer => true, _ => false };
            let d0, d1, s = read_body(rbuf[off..rlen], x.body);
            if s == INCOMPLETE {
                // A size or trailer line longer than rbuf can't fit.
                if off == 0 && rlen == rbuf.len { fail(400); }
                break;
            }
            if s != 200 {
                fail(400);
                break;
            }
            // A chunked body ends with its trailers, not data.
            let ended = chunked && x.body == BodyReader.None;
            let piece = rbuf[off + d0..if ended { off + d0 } else { off + d1 }];
            let trailers = rbuf[off + d0..if ended { off + d1 - 2 } else { off + d0 }];
            off += d1;
            x.taken += piece.len;
            // A chunk's size tells, before its data, whether it's too long.
            let coming = match x.body { ChunkData d => d.left, _ => 0 };
            if x.skip {
                done++;
                if x.taken > cfg.max_drain {
                    close();
                    break;
                }
                if x.body == BodyReader.None { guard settle() else { break; } }
                continue;
            }
            // A Content-Length beyond cfg.max_body is refused by parse, and an
            // upgraded connection has no body to limit.
            if x.taken + coming > cfg.max_body && x.body != BodyReader.Raw {
                fail(413);
                break;
            }
            if piece.len > 0 { call(Event { kind: BODY, req: gone, data: piece, whole: false, trailers: "" }); }
            if x.body == BodyReader.None && !x.answered && !x.stream.dropped {
                call(Event { kind: END, req: gone, data: "", whole: false, trailers: trailers });
            }
            guard settle() else { break; }
            continue;
        }
        if x.stream.open {
            if wbuf.len + shared_pending() >= write_buffer && !ROOM() {
                full = true;
                break;
            }
            // A MORE that neither sends, ends, nor waits would be called
            // forever.
            x.stream.moved = false;
            if !call(Event { kind: MORE, req: gone, data: "", whole: false, trailers: "" }) && !x.stream.moved &&
               x.stream.open && !x.stream.waiting {
                close();
                break;
            }
            guard settle() else { break; }
            continue;
        }
        guard off < rlen else { break; }
        if wbuf.len >= write_buffer && !ROOM() {
            full = true;
            break;
        }
        let req, status = parse(rbuf[off..rlen], max_head, max_body, max_line, max_fields);
        if status == INCOMPLETE { break; }
        if status != 200 {
            // h2c with prior knowledge (RFC 9113 §3.3): a plain connection
            // that opens with the preface, whole or its start, is h2's.
            if x.served == 0 && c.tls < 0 && h2_preface(rbuf[..rlen]) >= 0 {
                c.state = PREFACE;
                break;
            }
            turn_down(status);
            break;
        }
        // A body that fits in rbuf with its head is answered once it's whole,
        // and so is a chunked one that turns out to fit. A longer one goes to
        // the handler in pieces.
        let b0 = off + req.len;
        let room = rbuf.len - req.len;
        var whole = !req.chunked && req.body <= room;
        var wire = 0;
        if req.chunked || (req.body > 0 && whole) {
            let n, s = frame_body(rbuf[b0..rlen], req, room);
            if s == INCOMPLETE && !cfg.head_first {
                // The client may wait for this before it sends the body.
                if req.expect && !x.continued {
                    wbuf.append(INTERIM);
                    x.continued = true;
                }
                // The head ends the mark, though its handler waits for the body.
                if guarded { guest_unmark(x.stream.place, now); }
                break;
            }
            if s == INCOMPLETE || s == 413 && req.chunked {
                whole = false;
            } else if s != 200 {
                turn_down(s);
                break;
            } else {
                whole = true;
                wire = n;
            }
        }
        // The data and trailers of a chunked body. The trailers are sliced
        // only from a chunked body: sliced for every request, as rbuf[b0 +
        // t0..b0 + t1], they cost 6-11 instructions per request.
        var data: const u8[:] = rbuf[b0..b0 + wire];
        var trailers = data[..0];
        if req.chunked && whole {
            let n, t = dechunk(rbuf[b0..b0 + wire]);
            // frame_body measured it against rbuf's room, not max_body.
            if n > max_body {
                turn_down(413);
                break;
            }
            trailers = data[t..wire - 2];
            data = data[..n];
        }
        off = b0 + wire;
        // The request's state goes straight into c's slot, whose stream no
        // response holds open between requests.
        x.served++;
        x.keep_alive = req.keep_alive && !stopping && (max_requests <= 0 || x.served < max_requests);
        x.state = fresh;
        // The exchange's address for later (later_base): without a box,
        // where nothing waits, the connection's slot alone.
        if x.stream.later.box.slot >= 0 { x.stream.later.key = later_draw(later_slot(x.stream.later.key)); }
        let before = wbuf.len;
        if guarded {
            guest_unmark(x.stream.place, now);
            guest_turn(x.stream.place);
        }
        H(Event { kind: REQUEST, req: req, data: data, whole: whole, trailers: trailers }, &x.state,
          Reply { buf: wbuf, common: common, keep_alive: x.keep_alive, minor: req.minor,
                  head: req.method == "HEAD", stream: x.stream, fd: c.fd });
        done++;
        if x.stream.waiting && !x.stream.open && wbuf.len > before { unwait(); }
        retire(x.stream);
        if whole && !x.stream.open && !x.stream.waiting {
            if wbuf.len == before {
                // The handler didn't answer.
                refuse(wbuf, 500, common);
                if log { log_done(req, 500, wbuf.len - before, x.since); }
                close();
                break;
            }
            if log { log_done(req, x.stream.status, wbuf.len - before, x.since); }
            if req.expect { x.continued = false; }
            if !x.keep_alive {
                close();
                break;
            }
            continue;
        }
        // The exchange goes on past this call, in c's slot.
        x.body = if raw(x.stream) { BodyReader.Raw }
                 else if whole { BodyReader.None }
                 else if req.chunked { BodyReader.ChunkSize }
                 else { BodyReader.Length { left: req.body } };
        x.skip = false;
        x.taken = 0;
        x.answered = !x.stream.open && !x.stream.waiting && wbuf.len > before;
        x.sent = wbuf.len - before;
        x.began = x.since;
        if x.answered && log { log_done(req, x.stream.status, x.sent, x.began); }
        x.expect = req.expect;
        x.head = req.method == "HEAD";
        x.minor = req.minor;
        // A body dropped (drop_input) isn't asked for.
        if x.expect && !x.answered && !x.stream.open && !x.continued && !x.stream.dropped {
            wbuf.append(INTERIM);
            x.continued = true;
        }
        guard settle() else { break; }
    }
    let rest = rlen - off;
    if rest > 0 && off > 0 { rbuf[..rest].move_from(rbuf[off..rlen]); }
    return rest, done, full;
}

// Whether c's request has stopped short, for the sweep: the start of one in
// held, or a body not all arrived, that the handler hasn't answered yet,
// with nothing still to send.
fn owes_408(c, sending: bool) -> bool {
    return c.state == OPEN && !c.x.stream.open && !c.x.stream.waiting && !sending &&
        (c.held.len > 0 && c.x.body == BodyReader.None || c.x.body != BodyReader.None && !c.x.answered);
}

// Marks x's exchange answered by the loop's refusal of status, which CLOSED
// then carries (abandon).
fn refused<S>(x: Exchange<S>&, status: i32) {
    x.answered = true;
    x.stream.status = status;
}

// Whether a TLS connection whose exchange is x may end with close_notify: not
// after cut, nor with a response that hasn't ended, as at a MORE that does
// nothing or a stop's end, whose body a client reading to the close would
// otherwise take as whole (RFC 8446 §6.1). An upgraded connection's bytes
// have no end of their own, so it closes as any other.
fn notifies<S>(x: const Exchange<S>&) -> bool {
    return x.stream.framing != Framing.Cut && (!x.stream.open || raw(x.stream));
}

// How long connection c may wait without progress, in milliseconds, when it
// isn't idle: for the client to take a response, which writing says it
// hasn't yet, for a body's next piece, or for the rest of a request head.
fn busy_ms(c, writing: bool, cfg: const Config&) -> i64 {
    return if writing { cfg.write_ms }
           else if c.x.body == BodyReader.Raw { cfg.idle_ms }
           else if c.x.body != BodyReader.None { cfg.body_ms }
           else { cfg.request_ms };
}

// What a client must acknowledge for the sweep to restart write_ms without
// a send having gone (acked_step): one that takes less than about this per
// write_ms is closed as one that takes nothing is, rather than hold a
// response open at a few bytes a second (docs/decision-history.md).
let ACK_STEP: i32 = 16384;

// Whether the sweep samples connection c's unacknowledged bytes: HTTP/1.1
// with output waiting (writing), open or closing after its last response.
// A closing connection's sends already have write_ms (touch, wait);
// DRAINING's linger_ms bounds a client that only reads, and isn't moved.
// The loops check the TLS handshake after it.
fn sampled(c, writing: bool) -> bool {
    return c.h2 < 0 && writing && (c.state == OPEN || c.state == CLOSING);
}

// The sweep's step for a connection's sample: from base, the bytes
// unacknowledged at its baseline (negative for none), and q, those now
// (negative when it isn't sampled or the read failed), the new baseline,
// and whether write_ms restarts. It does once q is ACK_STEP below base, and
// q is the baseline then. A q above base, after a send went, is the
// baseline instead; a smaller fall keeps base, so falls add up across
// sweeps. A first sample, an empty queue, or none moves nothing.
fn acked_step(base: i32, q: i32) -> i32, bool {
    guard q > 0 && base > 0 else { return q, false; }
    if base - q >= ACK_STEP { return q, true; }
    return max(base, q), false;
}

// Restarts write_ms, which ends at until, for connection c, in slot i, with
// output that waits for its socket (writing), once its client has acknowledged
// ACK_STEP bytes since unacked's baseline for the slot (acked_step). Linux
// reports a full socket writable, and completes a send that waits, only once
// about a third of the send buffer is free, which a slow reader of a large
// buffer, taking bytes all along, can take longer than write_ms to free. max
// keeps a longer deadline, such as a refusal's linger_ms, that the socket's
// next take would replace anyway.
fn acked(c, i: i64, writing: bool, unacked: i32[>..]&, tls, until: i64) {
    let q = if sampled(c, writing) && (c.tls < 0 || tls_ready(tls, c.tls)) { net_unacked(c.fd) } else { -1 };
    guard q >= 0 || i < unacked.len else { return; }
    if i >= unacked.len { unacked.resize(i + 1, -1); }
    let base, moved = acked_step(unacked[i], q);
    if moved { c.deadline = max(c.deadline, until); }
    unacked[i] = base;
}

// The socket fd of the connection in slot i took more while output waits: a
// baseline the sweep has for it (acked) rises with what the socket holds now.
// The next sweep would take the higher count as the baseline, and miss what the
// client acknowledged since the send.
inline fn refilled(unacked: i32[>..]&, i: i64, fd: i32) {
    guard i < unacked.len && unacked[i] > 0 else { return; }
    unacked[i] = max(unacked[i], net_unacked(fd));
}

// Whether c is between requests, with nothing of one received or to send.
fn idle(c) -> bool {
    return c.held.len == 0 && c.x.body == BodyReader.None && !c.x.stream.open && !c.x.stream.waiting;
}

// At Config.max_conns, a client accepted takes the place of a quiet
// connection, as nginx's keep-alive connections give way when
// worker_connections runs out: the loop closes the one quiet longest, in
// nginx's order too. Where none is, epoll leaves clients in the backlog, and
// the ring stops accepting, but closes those it took already. A scan finds
// them, ROOM at most, nginx's most a time (roomy). Below the cap nothing
// runs. A connection that may give way: when it fell quiet (quiet_since),
// and its slot.
let ROOM = 32;
struct Quiet { at: i64, i: i64 }

// When connection c fell quiet: its deadline less the limit that set it,
// request_ms for one fresh from its accept, with no request or h2 preface
// read, and idle_ms after, where the turn that read one moved it. A TLS
// handshake that sent tickets moved a fresh one to idle_ms, which puts it
// later than it is. A connection that moves on is no longer the one its
// Quiet saw.
fn quiet_since(c, fresh: bool, cfg: const Config&) -> i64 {
    return c.deadline - (if fresh { cfg.request_ms } else { cfg.idle_ms });
}

// roomy's F for a slot that isn't quiet, and for one accepted in this pass,
// not read yet, which may be quiet once it is.
let NOT_QUIET: i64 = -0x7FFFFFFFFFFFFFFF;
let NOT_YET:   i64 = -0x7FFFFFFFFFFFFFFE;

// Whether a quiet connection can give way: spare's last, the one quiet
// longest, after a scan of the n slots where spare holds none still quiet.
// F(i) is slot i's quiet_since, NOT_QUIET, or NOT_YET; one whose time moved
// isn't the one spare holds. A scan that keeps fewer than ROOM keeps every
// one, and the next waits for the sweep, which clears known; until then,
// spared does without a scan. One that saw a NOT_YET sets unread, and the
// loop's next pass clears known, once that one has been read.
fn roomy<F>(spare: Quiet[>..<]&, known: bool&, unread: bool&, n: i64) -> bool {
    while spare.len > 0 {
        let q = spare[spare.len - 1];
        if q.i < n && F(q.i) == q.at { return true; }
        spare.pop();
    }
    guard !known else { return false; }
    for i in n {
        let at = F(i);
        if at == NOT_YET { unread = true; }
        guard at > NOT_YET && (spare.len < ROOM || at < spare[0].at) else { continue; }
        // A heap with the latest first, of the ROOM quiet longest.
        if spare.len == ROOM { spare.heap_pop() { a, b => a.at > b.at }; }
        spare.heap_push(Quiet { at: at, i: i }) { a, b => a.at > b.at };
    }
    sort(spare) { a, b => a.at > b.at };
    known = spare.len < ROOM;
    return spare.len > 0;
}

// With Config.max_trusted, connections come in two kinds: those the handler
// marked (trust), which keep their places, and guests. A guest that's quiet
// may give way at once, as any does without the option. One that has begun a
// TLS handshake or a request has GUEST_MS from its accept to show what the
// handler marks it for, and may go after that, whatever it's doing.
let GUEST_MS: i64 = 500;
// How often a full worker that needs places looks for them again: a guest whose
// time has ended since the last look may be older than those it found. A
// variable for the tests, which look less often.
var guest_look_ms: i64 = 10;
// When each connection was accepted or lost its mark, or TRUSTED for a marked
// one, by the loop's slots (Stream.place). Empty without Config.max_trusted,
// which trusted_most holds; and how many are marked.
var guests: i64[>..] = [];
let TRUSTED: i64 = -1;
// The number of each marked one's mark (Mark), and the last one given.
var guest_marks: i64[>..] = [];
var marks_given: i64      = 0;
var trusted_most = 0;
var trusted_n = 0;
// Added to the time of a guest that goes before the oldest.
let ANSWERED: i64 = -(1 << 40);

// Marks the connection of the request being handled, so that it doesn't give
// way to other clients at Config.max_conns (Config.max_trusted): for a handler
// that has checked who the client is. The head of the connection's next
// request ends the mark, and its handler marks it again or doesn't, so a
// client refused since loses it. In a long exchange, as an upgraded one, on
// false takes it off. On HTTP/2 the mark is the connection's, not the
// stream's: the last new head, or the last call here, decides. Returns
// whether the connection is marked: false past max_trusted marked ones, which
// changes nothing else, on HTTP/3, and at CLOSED, DONE and WORKER.
//
//   guard known(req) else { http::respond(out, 401, "text/plain", ""); return; }
//   http::trust(out);
fn trust(out: Reply, on: bool = true) -> bool {
    let i = out.stream.place as i64;
    guard trusted_most > 0 && i >= 0 && out.stream.timer.slot != OVER else { return false; }
    if !on { guest_unmark(i, net_clock_ms()); }
    else if guests[i] != TRUSTED && trusted_n < trusted_most {
        guests[i] = TRUSTED;
        trusted_n++;
        marks_given++;
        guest_marks[i] = marks_given;
    }
    return guests[i] == TRUSTED;
}

// One mark of a connection, by its number, which no other mark of the worker
// ever has: a slot is used again once its connection has closed.
struct Mark { place: i64 = -1, n: i64 = 0 }

// The mark of the request's connection, for a handler that keeps count of
// whose are marked: marked and unmark take it at any later event on the same
// worker, whatever became of the connection. It ends as the mark does, so the
// connection's next one is another. Without a mark, one that has ended.
//
//   if http::trust(out) { app.marks.push(http::mark(out)); }
fn mark(out: Reply) -> Mark {
    let i = out.stream.place as i64;
    return if guest_marked(i) { Mark { place: i, n: guest_marks[i] } } else { Mark { .. } };
}

// Whether m still holds: its connection is open, and no request's head has
// come on it since.
fn marked(m: Mark) -> bool { return guest_marked(m.place) && guest_marks[m.place] == m.n; }

// Takes m off its connection, which may give way from then on, whatever it's
// doing. Returns whether it still held.
fn unmark(m: Mark) -> bool {
    guard marked(m) else { return false; }
    guest_unmark(m.place, net_clock_ms());
    return true;
}

// A new connection, at place i, is a guest.
fn guest_new(i: i64, now: i64) {
    while guests.len <= i {
        guests.push(0);
        guest_marks.push(0);
        guest_turns.push(0);
        guest_noted.push(false);
    }
    guests[i] = now;
}

// Takes connection i's mark, if it has one: it's a guest as if accepted now.
fn guest_unmark(i: i64, now: i64) {
    guard guests[i] == TRUSTED else { return; }
    guests[i] = now;
    trusted_n--;
}

// Whether the connection in slot i, if any, is marked.
fn guest_marked(i: i64) -> bool { return i >= 0 && i < guests.len && guests[i] == TRUSTED; }

// roomy's time for a guest: from at, its guests, whether it was answered
// (over), and quiet, its quiet_since. NOT_QUIET for one that stays: a marked
// one, and a busy one within GUEST_MS.
fn guest_since(at: i64, over: bool, quiet: i64, now: i64) -> i64 {
    guard at != TRUSTED else { return NOT_QUIET; }
    if over { return at + ANSWERED; }
    if quiet == NOT_YET { return NOT_YET; }
    return if quiet != NOT_QUIET || now - at >= GUEST_MS { at } else { NOT_QUIET };
}

// The slots of guests that asked something, whose exchange ended, or whose
// blocked output the socket took, since the loop last looked for room: those
// among them that were answered, with all of it sent, go first. The drivers
// note them (guest_turn), not the loops' turns, where even a branch not taken
// cost 1-2% of a request's instructions. A slot is in the list once
// (guest_noted), so the list has room for all. One still sending is noted again
// once it has sent. An array and its length, since a loop that refers to
// globals can't shrink one.
var guest_turns:   i64[>..]  = [];
var guest_noted:   bool[>..] = [];
var guest_turns_n: i64       = 0;

fn guest_turn(i: i64) {
    guard !guest_noted[i] else { return; }
    guest_noted[i] = true;
    guest_turns[guest_turns_n] = i;
    guest_turns_n++;
}

// The most candidates a loop keeps before it forgets them and starts over with
// those answered since.
let SPARE_MOST = 128;

// Whether a loop with guests may scan its n slots sooner than guest_look_ms
// after the last scan, once given connections gave way since: each pays for 64
// slots, and ROOM, which is what a scan finds, for all. Requests alone never
// cause a scan, however many come.
fn look_paid(given: i64, n: i64) -> bool { return given >= ROOM || given * 64 >= n; }

// The scans of a loop with guests, for the tests.
var guest_looks: i64 = 0;

// Whether connection c was answered: it's between requests, with none of the
// next one's bytes, or its client sends the rest of a refused one, or it closes.
fn guest_over(c) -> bool {
    return c.state != OPEN || c.x.served > 0 && !c.x.stream.open && !c.x.stream.waiting &&
        (if c.x.body == BodyReader.None { c.held.len == 0 } else { c.x.answered });
}

// Whether spare's last is still quiet, after dropping those that aren't.
fn spared<F>(spare: Quiet[>..<]&, n: i64) -> bool {
    while spare.len > 0 {
        let q = spare[spare.len - 1];
        if q.i < n && F(q.i) == q.at { return true; }
        spare.pop();
    }
    return false;
}

// The handler of serve(cfg) and serve_epoll(cfg) on an Event: calls H(req,
// body, out) at REQUEST, with the body when it came whole and an empty one
// otherwise, which is dropped as it arrives. H can't tell an empty chunked
// body from one dropped, so a chunked body that doesn't come whole is
// refused with 413. Inline: as a call, gcc kept it, and H with it, out of
// line, which cost 60-120 instructions per request.
//
//   http::serve(cfg, fresh) { ev, st, out => http::whole(ev, out) { req, body, o => ... }; }
inline fn whole<H>(ev: Event, out: Reply) {
    if ev.kind != REQUEST { return; }
    if ev.req.chunked && !ev.whole {
        out.keep_alive = false;
        start(out, 413);
        finish(out, NO_TYPE, "");
        return;
    }
    H(ev.req, ev.data, out);
}

// A body limit for one route, below Config.max_body, for a handler that
// takes the body in pieces: call it at REQUEST and at each BODY, with taken
// in the request's state. Returns whether the body is within limit bytes so
// far; past it, answers 413 and closes the connection, rather than drop the
// rest. A Content-Length is checked at REQUEST, and a chunked body as it
// comes. The handler mustn't have answered yet.
fn body_within(taken: i64&, ev: Event, out: Reply, limit: i64) -> bool {
    var over = false;
    if ev.kind == REQUEST {
        taken = ev.data.len;
        over = !ev.whole && !ev.req.chunked && ev.req.body > limit;
    } else if ev.kind == BODY {
        taken += ev.data.len;
    }
    guard over || taken > limit else { return true; }
    out.keep_alive = false;
    start(out, 413);
    finish(out, NO_TYPE, "");
    return false;
}

// A run of the worker's pool, gathered, and the bytes promised it: its
// bytes are gathered[at..at + len], in a run of cap bytes, which never grows
// past most. For gather, its first head bytes are the request's head,
// rebuilt, and then come the body's so far. len is 0 while nothing is
// gathered, and most 0 until gather_promise.
struct Gather { at: i64 = 0, cap: i64 = 0, len: i64 = 0, head: i64 = 0, most: i64 = 0 }

// Each worker's pool, a run for each Gather. A worker's globals are its own
// (spec §11.2), and the workers of a program that never gathers have none.
reusable[] var gathered: u8[>..] = [];

// The most bytes a worker's pool may promise its runs at once, unless
// gather_budget says otherwise.
let GATHER_BUDGET: i64 = 64 << 20;

// The worker's budget, and the bytes of it promised.
var gather_most:     i64 = GATHER_BUDGET;
var gather_promised: i64 = 0;

// Sets the most bytes this worker's pool may promise its runs at once. A
// worker copies main's globals at spawn, so main sets it for every worker
// before run, or a worker for itself before its loop.
fn gather_budget(bytes: i64) { gather_most = bytes; }

// Promises g up to most bytes of the worker's pool and returns true, or
// returns false, promising nothing, when the budget can't hold them beside
// what it has promised. g holds no promise yet; gather_grow grows one it
// holds.
fn gather_promise(g: Gather&, most: i64) -> bool {
    guard gather_promised + most <= gather_most else { return false; }
    gather_promised += most;
    g.most = most;
    return true;
}

// Grows g's promise to most bytes, more than it holds, and returns true, or
// returns false, changing nothing, when the budget can't hold the rise. For
// gather_piece; not part of the documented API.
fn gather_grow(g: Gather&, most: i64) -> bool {
    guard gather_promised + most - g.most <= gather_most else { return false; }
    gather_promised += most - g.most;
    g.most = most;
    return true;
}

// Appends data to g's run, which may hold limit bytes in all, and returns
// 200; or returns 413, appending nothing, where data would take it past
// limit, or 503 where the budget can't hold it. A run past its promise grows
// the promise first, as bytes arrive: to twice what it was, or what the run
// then holds if more, and never past limit; or, where the budget has no room
// for that, to what the run holds. The run starts at 16 KB and doubles as it
// fills, up to the promise.
fn gather_piece(g: Gather&, data: const u8[:], limit: i64) -> i32 {
    let n = g.len + data.len;
    guard n <= limit else { return 413; }
    if n > g.most {
        guard gather_grow(g, min(max(n, 2 * g.most), limit)) || gather_grow(g, n) else { return 503; }
    }
    if n > g.cap {
        let cap = min(max(max(n, g.cap * 2), 16384), g.most);
        let run = gathered.realloc_slice(gathered[g.at..g.at + g.cap], cap);
        g.at = gathered.index_of(run[0]);
        g.cap = cap;
    }
    gathered[g.at + g.len..g.at + n].move_from(data);
    g.len = n;
    return 200;
}

// Frees g's run and keeps its promise, for a run that fills again.
fn gather_clear(g: Gather&) {
    if g.cap > 0 { gathered.free_slice(gathered[g.at..g.at + g.cap]); }
    g = Gather { most: g.most, .. };
}

// Frees g's run and gives back its promise.
fn release_gather(g: Gather&) {
    gather_promised -= g.most;
    if g.cap > 0 { gathered.free_slice(gathered[g.at..g.at + g.cap]); }
    g = Gather { .. };
}

// Promises g req's head, rebuilt, and copies it in, whose bytes the read
// buffer holds only until the handler returns. The body's bytes are
// promised as gather_piece appends them. Returns false, promising nothing,
// when the worker's budget can't hold the head.
fn gather_head(g: Gather&, req: const Request&) -> bool {
    var version: u8[..16] = [];
    format(version, " HTTP/1.", req.minor, "\r\n");
    let head = req.method.len + 1 + req.target.len + version.len + req.fields.len + 2;
    guard gather_promise(g, head) else { return false; }
    gather_piece(g, req.method, head);
    gather_piece(g, " ", head);
    gather_piece(g, req.target, head);
    gather_piece(g, version, head);
    gather_piece(g, req.fields, head);
    gather_piece(g, "\r\n", head);
    g.head = g.len;
    return true;
}

// The handler of serve(cfg, fresh) or serve_epoll(cfg, fresh) on an Event,
// ahead of H, for bodies of any size up to limit: calls H(req, body, out)
// once per request, with the whole body. A body that came with its head
// goes to H at REQUEST. A longer one is gathered as it arrives, and goes to
// H at END, with the head parsed again from a copy, as the read buffer is
// reused. g, in the request's state, holds the gathered bytes, which END and
// CLOSED give back. Past limit, at most Config.max_body, answers 413 and
// closes, as body_within does. g is promised the head and then the body's
// bytes as they arrive (gather_piece), and a head or a piece the worker's
// budget can't hold gets 503 with Retry-After, and the connection closes.
// H can't keep req or body past its call.
//
//   http::serve(cfg, St { .. }) { ev, st, out =>
//       http::gather(ev, st.body, out, 1 << 24) { req, body, o => ... };
//   }
inline fn gather<H>(ev: Event, g: Gather&, out: Reply, limit: i64) {
    if ev.kind == REQUEST {
        let over = if ev.whole { ev.data.len > limit } else { !ev.req.chunked && ev.req.body > limit };
        if over {
            too_large(out);
        } else if ev.whole {
            H(ev.req, ev.data, out);
        } else if !gather_head(g, ev.req) {
            too_busy(out);
        }
    } else if g.len == 0 {
        // Nothing gathered: answered at REQUEST, or past the limit.
    } else if ev.kind == BODY {
        let status = gather_piece(g, ev.data, g.head + limit);
        if status != 200 {
            release_gather(g);
            if status == 413 { too_large(out); } else { too_busy(out); }
        }
    } else if ev.kind == END {
        // Limits of the head's own size take back what parse took at REQUEST.
        let req, status = parse(gathered[g.at..g.at + g.head], g.head, limit, g.head, g.head);
        if status == 200 {
            H(req, gathered[g.at + g.head..g.at + g.len], out);
        } else {
            start(out, 500);
            finish(out, NO_TYPE, "");
        }
        release_gather(g);
    } else if ev.kind == CLOSED {
        release_gather(g);
    }
}

fn too_large(out: Reply) {
    out.keep_alive = false;
    start(out, 413);
    finish(out, NO_TYPE, "");
}

fn too_busy(out: Reply) {
    out.keep_alive = false;
    start(out, 503);
    finish(out, "Retry-After: 1\r\nContent-Length: ", "");
}
