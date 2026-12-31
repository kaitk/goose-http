// HTTP/1.1's write_ms on io_uring, the emulated ring, and serve_epoll, for
// clients that read slowly. Linux completes a send that waits, or reports
// the socket writable, only once about a third of its send buffer is free:
// at 64 KiB/s, a third of a socket's 2.3 MB takes 12 s. The sweep sees the
// bytes the client acknowledges meanwhile, so one that reads slowly and then
// fast gets every byte, of copied and of shared bytes, and of a whole
// response to Connection: close, as does one that reads fast and then
// slowly. A client that reads nothing, or stops reading, is closed at
// write_ms, as is one that reads below ACK_STEP a write_ms, one whose paused
// handler goes on sending, and one on a slot whose last connection was
// sampled. A response the socket took whole keeps its connection open past
// write_ms. Only Linux samples: the runner skips this on macOS and Windows.
import std;
import http from "../../";
import check from "../";
import http.shared;

extern fn test_dial_small(port: i32, rcvbuf: i32, mss: i32) -> i32;

let WRITE_MS = 2000;
// The sizes of the responses, by kind (handle).
let BIG = 20 << 20;
let MID = 6 << 20;
let WHOLE = 65536;
// A paused response's pieces, up to FILL, and then a little each time.
let PIECE = 65536;
let FILL = 8 << 20;
// A small client's receive buffer, which the kernel doubles.
let RCVBUF = 16384;
// Slow readers' rates, in bytes a second, and when each part of their
// reading ends, in milliseconds from the requests (Plan). A client
// acknowledges in steps of its receive window: with RCVBUF, every 0.4 s at
// most at SLOW, and every 3 s at 8 KiB/s, which write_ms at 2 s can't wait for.
let SLOW = 65536;
// Below ACK_STEP a write_ms, in segments of MSS bytes, whose small send
// buffer still takes seconds to free a third of at this rate.
let TRICKLE = 2048;
let MSS = 536;
let SLOW_MS = 7500;
let STOP_MS = 4500;
let LATER = 163840;
let LATER_MS = 6000;
let WHOLE_MS = WRITE_MS + 2500;
let HANG_MS = 1500;
let REUSE_MS = 1700;
let RUN_MS = 11500;
// Room for a response's head in a slow reader's first read.
let HEAD = 4096;
let ALL: i64 = 1 << 40;

// Server-side, by client: when its request came, and when its connection
// closed, in each thread's own copy, which /times gives main.
var asked_at:  i64[48] = [0; 48];
var closed_at: i64[48] = [0; 48];

struct St { id: i64 = -1, kind: u8 = 0, sent: i64 = 0 }

fn bytes(n: i64) -> u8[>..] {
    var b: u8[>..] = [];
    b.resize(n, 'x');
    return b;
}

fn size_of(kind: u8) -> i64 {
    return if kind == 'c' || kind == 's' { BIG } else if kind == 'm' || kind == 'r' { MID } else { WHOLE };
}

// /<kind><id>: c and m send their bytes, and s its shared ones, then wait
// with nothing unsent; p sends pieces at each TIMEOUT; w and r answer whole,
// r to a request with Connection: close, which leaves its connection closing.
fn handle(ev: http::Event, st: St&, out: http::Reply, blob: http::Shared) {
    if ev.kind == http::REQUEST {
        let t = ev.req.target;
        if t == "/times" {
            var b: u8[>..] = [];
            for i in 48 { b.append(str(asked_at[i], " ", closed_at[i], " ")); }
            http::respond(out, 200, "text/plain", b);
            return;
        }
        st.kind = t[1];
        st.id = t[2] - 'A';
        asked_at[st.id] = http::net_clock_ms();
        if st.kind == 'w' || st.kind == 'r' {
            http::respond(out, 200, "text/plain", bytes(size_of(st.kind)));
            return;
        }
        if st.kind == 'p' {
            http::begin(out, 200, -1);
            http::send(out, bytes(PIECE));
            st.sent = PIECE;
            http::later(out, 2);
            return;
        }
        if st.kind == 's' {
            http::upgrade(out, "bytes");
            assert(http::send_shared(out, blob, 0, BIG));
        } else {
            http::begin(out, 200, size_of(st.kind));
            http::send(out, bytes(size_of(st.kind)));
        }
        http::later(out, 60000);
    } else if ev.kind == http::TIMEOUT {
        if st.kind != 'p' {
            http::end(out);
            return;
        }
        let n = if st.sent < FILL { PIECE } else { 100 };
        http::send(out, bytes(n));
        st.sent += n;
        http::later(out, 2);
    } else if ev.kind == http::CLOSED {
        if closed_at[st.id] == 0 { closed_at[st.id] = http::net_clock_ms(); }
    }
}

thread_fn on_ring(cfg: http::Config, blob: http::Shared) {
    http::exit_on_error(http::serve(cfg, St { .. }) { ev, st, out => handle(ev, st, out, blob); });
}

thread_fn on_epoll(cfg: http::Config, blob: http::Shared) {
    http::exit_on_error(http::serve_epoll(cfg, St { .. }) { ev, st, out => handle(ev, st, out, blob); });
}

// Loop k's settings: io_uring, which fails rather than fall back to the
// emulation, the emulated ring, and epoll.
fn config(port: i32, k: i64) -> http::Config {
    return http::Config { address: "127.0.0.1", port: port + k as i32, workers: 1, write_ms: WRITE_MS, grace_ms: 200,
                          require_ring: k == 0, emulate_ring: k == 1, mail_slots: 64, max_waiting: 64, .. };
}

// How a client reads: slowly, then all; slowly, then nothing; nothing at
// all; all of MID, then slower than a send buffer's third in write_ms, then
// all; nothing until WHOLE_MS, then all, twice; and below the floor,
// ACK_STEP a write_ms, with segments of MSS bytes, which it acknowledges
// as it reads.
enum Plan { Slowly, Stops, Never, FastSlow, Again, Trickle }

struct Client { s: http::Socket, id: i64, kind: u8, plan: Plan, got: i64 = 0, head: i64 = -1,
                closed: bool = false, mark: i64 = 0, base: i64 = 0, asks: i64 = 0, done: bool = false }

fn body(c: const Client&) -> i64 { if c.head < 0 { 0 } else { c.got - c.head } }

fn ask(c: Client&) {
    var req: u8[>..] = [];
    req.append("GET /");
    req.push(c.kind);
    req.push('A' + c.id as u8);
    req.append(if c.kind == 'r' { " HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n" } else { " HTTP/1.1\r\nHost: x\r\n\r\n" });
    assert(http::send_all(c.s, req, 1000).code == 0);
    c.asks++;
}

// A client of the server on port, with a small receive buffer unless small
// is false; for an mss above 0, the smallest, and segments of mss bytes.
fn dial(port: i32, small: bool, mss: i32) -> http::Socket {
    for i in 500 {
        if small {
            let fd = test_dial_small(port, if mss > 0 { 1 } else { RCVBUF }, mss);
            if fd >= 0 { return http::Socket { fd: fd }; }
        } else {
            let s, e = http::connect("127.0.0.1", port, 1000);
            if e.code == 0 { return s; }
        }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
}

fn client(port: i32, id: i64, kind: u8, plan: Plan) -> Client {
    var c = Client { s: dial(port, plan != Plan.FastSlow, if plan == Plan.Trickle { MSS } else { 0 }), id: id,
                     kind: kind, plan: plan };
    ask(c);
    return c;
}

// The bytes, head included, c may have read by t.
fn allowed(c: Client&, t: i64) -> i64 {
    if c.plan == Plan.Slowly { return if t < SLOW_MS { HEAD + t * SLOW / 1000 } else { ALL }; }
    if c.plan == Plan.Stops { return HEAD + min(t, STOP_MS) * SLOW / 1000; }
    if c.plan == Plan.Never { return 0; }
    if c.plan == Plan.Trickle { return HEAD + t * TRICKLE / 1000; }
    if c.plan == Plan.Again { return if t < WHOLE_MS { 0 } else { ALL }; }
    if c.mark == 0 {
        if body(c) < MID { return ALL; }
        c.mark = t;
        c.base = c.got;
    }
    return if t - c.mark < LATER_MS { c.base + (t - c.mark) * LATER / 1000 } else { ALL };
}

// Reads what c may have by t, without waiting.
fn read(c: Client&, buf: u8[:], t: i64) {
    let due = allowed(c, t);
    while !c.closed && !c.done && c.got < due {
        let n = http::recv(c.s, buf[..min(buf.len, due - c.got)]);
        if n == -http::EAGAIN { return; }
        if n <= 0 {
            c.closed = true;
            return;
        }
        // The head comes whole in the first bytes, over loopback.
        if c.head < 0 { c.head = find(buf[..n], "\r\n\r\n") + 4; }
        c.got += n;
        if body(c) == size_of(c.kind) {
            if c.plan != Plan.Again || c.asks == 2 {
                c.done = true;
                return;
            }
            c.got = 0;
            c.head = -1;
            ask(c);
        }
    }
}

fn whole(c: const Client&) -> u8[>..] {
    return if c.done { str("every byte") } else if c.closed { str("closed early") } else { str("open, short") };
}

// The server on port's asked_at and closed_at, by client, in turn.
fn times(port: i32) -> i64[>..] {
    var s = dial(port, false, 0);
    assert(http::send_all(s, "GET /times HTTP/1.1\r\nHost: x\r\n\r\n", 1000).code == 0);
    var buf: u8[8192] = [0; 8192];
    let n = http::recv(s, buf, 3000);
    http::hangup(s);
    assert(n > 0);
    var got: i64[>..] = [];
    var v:   i64      = 0;
    for ch in buf[find(buf[..n], "\r\n\r\n") + 4..n] {
        if ch == ' ' {
            got.push(v);
            v = 0;
        } else {
            v = v * 10 + (ch - '0');
        }
    }
    assert(got.len == 96);
    return got;
}

// Whether c's connection closed between lo and hi milliseconds after from,
// as at, the server's times, has it; from 0 is c's request.
fn closed(c: const Client&, at: const i64[:], from: i64, lo: i64, hi: i64) -> u8[>..] {
    let when = at[c.id * 2 + 1];
    guard when > 0 else { return str("open"); }
    let d = when - (if from == 0 { at[c.id * 2] } else { from });
    return if d >= lo && d <= hi { str("closed at write_ms") } else { str("closed after ", d, " ms") };
}

// A send raises a baseline the sweep has, to what the socket holds then, and
// starts none (http::refilled): the client's acknowledgements since then count.
fn refills(port: i32) {
    // Its clients wait in the backlog, and nothing reads them.
    let a, _ = http::address("127.0.0.1");
    let l = http::net_listen(a.ip, port, 1, 0);
    assert(l >= 0);
    let s, e = http::connect("127.0.0.1", port, 1000);
    assert(e.code == 0);
    var body: u8[>..] = [];
    body.resize(BIG, 'x');
    while http::net_send(s.fd, body) > 0 {}
    sleep_ms(100);
    let held = http::net_unacked(s.fd);
    var base: i32[>..] = [1, -1];
    for i in 3 { http::refilled(base, i, s.fd); }
    print("a send raises a baseline: ", held > 1 && base[0] == held, ", and starts none: ", base[1] == -1 && base.len == 2);
    http::hangup(s);
    http::net_close(l);
}

fn main() {
    var shared: u8[>..] = [];
    shared.resize(BIG, 's');
    let blob, e = http::shared_put(shared, 1);
    assert(e == 0);
    let port = check::ports(4);
    refills(port + 3);
    let w = [
        thread_spawn(on_ring, config(port, 0), blob),
        thread_spawn(on_ring, config(port, 1), blob),
        thread_spawn(on_epoll, config(port, 2), blob),
    ];
    let names = ["serve", "serve, emulated", "serve_epoll"];
    // Each loop's clients, PER of them, and then the one that takes the slot
    // of its last, which hangs up at HANG_MS.
    let PER = 10;
    var clients: Client[>..] = [];
    for k in 3 {
        let p = port + k as i32;
        let b = k * 16;
        clients.push(client(p, b, 'c', Plan.Slowly));
        clients.push(client(p, b + 1, 's', Plan.Slowly));
        clients.push(client(p, b + 2, 's', Plan.FastSlow));
        clients.push(client(p, b + 3, 'm', Plan.Never));
        clients.push(client(p, b + 4, 'm', Plan.Stops));
        clients.push(client(p, b + 5, 'p', Plan.Never));
        clients.push(client(p, b + 6, 'w', Plan.Again));
        clients.push(client(p, b + 7, 'r', Plan.Slowly));
        clients.push(client(p, b + 8, 'm', Plan.Trickle));
        clients.push(client(p, b + 9, 'm', Plan.Never));
    }
    var reused: Client[>..] = [];
    var buf:    u8[65536]   = [0; 65536];
    let start = http::net_clock_ms();
    while http::net_clock_ms() - start < RUN_MS {
        sleep_ms(20);
        let t = http::net_clock_ms() - start;
        for &c in clients { read(c, buf, t); }
        if t >= HANG_MS && reused.len == 0 {
            for k in 3 { http::hangup(clients[k * PER + PER - 1].s); }
            sleep_ms(REUSE_MS - HANG_MS);
            for k in 3 { reused.push(client(port + k as i32, k * 16 + 10, 'm', Plan.Never)); }
        }
    }
    // A sweep comes when a wait ends past the last one's second, and a wait
    // lasts up to a second: on a quiet loop, sweeps come up to 2 s apart.
    let GAP = 2000;
    // The client below the floor frees a third of its small send buffer now
    // and then, whose send restarts write_ms as it always did; kept by every
    // fall, it stays open for the whole run.
    let FLOOR_MS = 8000;
    for k in 3 {
        let c = clients[k * PER..k * PER + PER];
        let r = reused[k];
        let at = times(port + k as i32);
        print(names[k], ": slow, then fast: ", whole(c[0]), "; of shared bytes: ", whole(c[1]),
              "; fast, then slow: ", whole(c[2]), "; with Connection: close: ", whole(c[7]),
              "; taken whole, then asked again: ", whole(c[6]));
        print(names[k], ": reads nothing: ", closed(c[3], at, 0, WRITE_MS - 100, WRITE_MS + GAP + 500),
              "; stops reading: ", closed(c[4], at, start + STOP_MS, WRITE_MS - 1000, WRITE_MS + 2 * GAP + 500),
              "; paused, reads nothing: ", closed(c[5], at, 0, WRITE_MS - 100, WRITE_MS + GAP + 1000),
              "; on a reused slot: ", closed(r, at, 0, WRITE_MS - 100, WRITE_MS + GAP + 500),
              "; below the floor: ", closed(c[8], at, 0, WRITE_MS - 100, FLOOR_MS));
    }
    for &c in clients { http::hangup(c.s); }
    for &c in reused { http::hangup(c.s); }
    http::stop();
    for t in w { thread_wait(t); }
}
