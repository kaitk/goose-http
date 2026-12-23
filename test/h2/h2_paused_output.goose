// Which h2 connections idle_ms ends while a response is paused with later, on
// both loops, over h2c and TLS. While output with response bytes waits for
// the socket, the socket has idle_ms to take some, whatever the handler
// writes or the client sends meanwhile. A stream that waits keeps its
// connection past idle_ms only with nothing unsent. Every connection runs at
// once.
// Windows lacks serve_epoll.
import std;
import http from "../../";
import http.hpack;
import http.h2frame;
import tls from "github.com/kaitk/goose-tls@v0.0.11";
import http.tls;

let IDLE_MS = 1500;
// When a LATE stream sends: after a sweep past idle_ms, which must not end
// it. Its output then has idle_ms. Without that, the next sweep, within a
// second, would end it: EARLY_MS is between the two.
let LATE_MS = 2600;
let EARLY_MS = 1250;
// After the last sweep that could end a connection, with time to spare.
let RUN_MS = 6000;
let TICK_MS = 50;
// More than the socket's buffers take, and for SLOW more than its client
// reads in RUN_MS, at READ bytes a tick.
let FILL = 8 << 20;
let SLOW_FILL = 24 << 20;
let PIECE = 65536;
let READ = 131072;
// Requests past h2_max_streams, each answered with a RST_STREAM, whose bytes
// alone are more than the socket's buffers take.
let REFUSED = 400000;

// What a connection's stream 1 does, and its client.
let TIMER = 0;
let WOKEN = 1;
let PINGED = 2;
let LATE = 3;
let CONTROL = 4;
let BESIDE = 5;
let SLOW = 6;
let QUIET = 7;
let QUIET_PINGED = 8;
let KINDS = 9;
let NAMES = [
    "takes nothing, resumed by TIMEOUT",
    "takes nothing, resumed by WAKE",
    "takes nothing, sends PINGs",
    "takes nothing of a response after a long wait",
    "takes nothing but control frames wait, sends PINGs",
    "holds another stream's DATA with its window",
    "reads slowly, always behind",
    "has nothing to take",
    "has nothing to take, sends PINGs",
];
// BESIDE's stream 3, whose DATA its window holds.
let HELD = 9;

struct St { kind: i64 = -1, at: i64 = 0, sent: i64 = 0, late: i64 = 0 }

// How the worker's streams of each kind ended, over h2c and then over TLS:
// 'c' with CLOSED, 'e' where that came early for a LATE one, and '-' for
// neither. And where the WOKEN ones wait.
var ended:    u8[2 * KINDS + 2]      = ['-'; 2 * KINDS + 2];
var sleepers: http::MailAddress[>..] = [];

fn send(st: St&, out: http::Reply, n: i64) {
    var b: u8[>..] = [];
    b.resize(n, 'x');
    http::send(out, b);
    st.sent += n;
}

// The next piece of a response: up to its kind's fill, and then a little.
fn more(st: St&, out: http::Reply) {
    send(st, out, if st.sent < (if st.kind == SLOW { SLOW_FILL } else { FILL }) { PIECE } else { 100 });
}

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST {
        if ev.req.target == "/ended" {
            http::respond(out, 200, "text/plain", ended);
            return;
        }
        let at, ok = parse_int(ev.req.target[1..]);
        assert(ok);
        st.at = at;
        st.kind = at / 2;
        http::begin(out, 200, -1);
        send(st, out, if st.kind == HELD { 1000 } else { 10 });
        if st.kind == WOKEN { sleepers.push(http::later(out, 60000)); }
        else { http::later(out, if st.kind <= PINGED || st.kind == SLOW { 2 } else if st.kind == LATE { LATE_MS } else { 60000 }); }
    } else if ev.kind == http::TIMEOUT {
        if st.kind == LATE {
            st.late = http::net_clock_ms();
            send(st, out, FILL);
            http::later(out, 60000);
            return;
        }
        // SLOW's connection stays open, so it wakes the others' to the end.
        if st.kind == SLOW { for a in sleepers { http::wake(a, 1); } }
        more(st, out);
        http::later(out, 2);
    } else if ev.kind == http::WAKE {
        more(st, out);
        http::later(out, 60000);
    } else if ev.kind == http::CLOSED && st.kind >= 0 {
        let early = st.late == 0 || http::net_clock_ms() - st.late < EARLY_MS;
        ended[st.at] = if st.kind == LATE && early { 'e' } else { 'c' };
    }
}

thread_fn on_ring(cfg: http::Config, ctx: tls::Context) {
    var server = http::tls_server(ctx);
    http::exit_on_error(http::serve(cfg, St { .. }, server) { ev, st, out => handle(ev, st, out); });
    http::release(server);
}

thread_fn on_epoll(cfg: http::Config, ctx: tls::Context) {
    var server = http::tls_server(ctx);
    http::exit_on_error(http::serve_epoll(cfg, St { .. }, server) { ev, st, out => handle(ev, st, out); });
    http::release(server);
}

fn dial(port: i32) -> http::Socket {
    for i in 500 {
        let s, e = http::connect("127.0.0.1", port, 1000);
        if e.code == 0 { return s; }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
}

// What the clients have still to send.
reusable[] var pool: u8[>..] = [];

// A connection: its frames still to send, sealed over TLS, from at on.
struct Client { kind: i64, s: http::Socket, secure: bool, conn: tls::Conn, out: u8[:], at: i64 = 0 }

// Gives c frames to send, once the last have gone.
fn write(c: Client&, frames: const u8[:]) {
    var bytes: u8[>..] = [];
    if !c.secure { bytes.append(frames); }
    var buf: u8[16384] = [0; 16384];
    var at = 0;
    while c.secure && at < frames.len {
        let n = min(frames.len - at, buf.len);
        assert(tls::write(c.conn, frames[at..at + n]) == n);
        at += n;
        loop {
            let k = tls::drain(c.conn, buf);
            guard k > 0 else { break; }
            bytes.append(buf[..k]);
        }
    }
    c.out = pool.alloc_slice(bytes.len);
    c.out.move_from(bytes[..]);
    c.at = 0;
}

// Sends what the socket takes.
fn push(c: Client&) {
    guard c.out.len > 0 else { return; }
    while c.at < c.out.len {
        let n = http::send(c.s, c.out[c.at..]);
        guard n > 0 else { return; }
        c.at += n;
    }
    pool.free_slice(c.out);
    c.out = c.out[..0];
}

fn handshake(c: Client&) {
    var buf: u8[16384] = [0; 16384];
    loop {
        let r = tls::handshake(c.conn);
        loop {
            let n = tls::drain(c.conn, buf);
            guard n > 0 else { break; }
            assert(http::send_all(c.s, buf[..n], 1000).code == 0);
        }
        guard r == tls::WANT_INPUT else { break; }
        let n = http::recv(c.s, buf, 5000);
        assert(n > 0);
        tls::feed(c.conn, buf[..n]);
    }
    assert(tls::alpn(c.conn) == "h2");
}

fn get(out: u8[>..]&, enc: http::HpackTable&, id: i64, at: i64) {
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", "GET");
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", str("/", at));
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, id, fb, true);
}

fn open(port: i32, kind: i64, secure: bool, ctx: tls::Context) -> Client {
    var c = Client { kind: kind, s: dial(port), secure: secure, conn: tls::Conn { .. }, out: pool[..0] };
    if secure {
        c.conn = tls::connect(ctx, "localhost");
        handshake(c);
    }
    return c;
}

// Sends c's requests.
fn ask(c: Client&) {
    let kind = c.kind;
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { initial_window_size: if kind == BESIDE { 100 } else { http::H2_MAX_WINDOW }, .. });
    http::h2_write_window_update(out, 0, http::H2_MAX_WINDOW - 65535);
    var enc = http::hpack_table();
    let at = 2 * kind + (if c.secure { 1 } else { 0 });
    get(out, enc, 1, at);
    if kind == BESIDE { get(out, enc, 3, 2 * HELD); }
    if kind == CONTROL {
        get(out, enc, 3, at);
        // The table holds the request now, so the rest are alike but for
        // their ids.
        var one: u8[>..] = [];
        get(one, enc, 5, at);
        for i in REFUSED {
            let id = 5 + 2 * i;
            one[6] = (id >> 16 & 255) as u8;
            one[7] = (id >> 8 & 255) as u8;
            one[8] = (id & 255) as u8;
            out.append(one);
        }
    }
    write(c, out);
    push(c);
}

fn look(port: i32) -> u8[>..] {
    var s = dial(port);
    assert(http::send_all(s, "GET /ended HTTP/1.1\r\nHost: x\r\n\r\n", 1000).code == 0);
    var buf: u8[4096] = [0; 4096];
    let n = http::recv(s, buf, 5000);
    http::hangup(s);
    assert(n > 0);
    return str(buf[find(buf, "\r\n\r\n") + 4..n]);
}

fn main() {
    var chain: u8[>..] = [];
    var key:   u8[>..] = [];
    let failed = tls::run() {
        let k = tls::key_generate(tls::P256);
        chain = tls::self_signed(k, ["localhost"], 1);
        key = tls::key_pem(k);
        tls::free(k);
    };
    assert(failed.len == 0);
    let sctx, sok = tls::server(chain, key, ["h2"]);
    let cctx, cok = tls::client_trusting(chain, ["h2"]);
    assert(sok && cok);

    // Below the ephemeral ports (32768 up), where another test's client blocks the bind.
    let port = 20000 + (random_seed() % 9000) as i32;
    var cfg = http::Config { address: "127.0.0.1", port: port, workers: 1, idle_ms: IDLE_MS, h2_max_streams: 2,
                             max_queued: 64 << 20, mail_slots: 64, max_waiting: 64, .. };
    cfg.listeners.push(http::Listener { port: port + 1, tls: true, .. });
    var other = cfg;
    other.port = port + 2;
    other.listeners[0].port = port + 3;
    let a = thread_spawn(on_epoll, cfg, sctx);
    let b = thread_spawn(on_ring, other, sctx);

    var clients: Client[>..] = [];
    // A kind at a time, and SLOW last: on a busy machine, connecting them all
    // can take longer than IDLE_MS, in which a TLS client must send a request,
    // and SLOW must be read from.
    for i in KINDS {
        let kind = (SLOW + 1 + i) % KINDS;
        for k in 4 { clients.push(open(port + k as i32, kind, k % 2 == 1, cctx)); }
        for &c in clients { if c.kind == kind { ask(c); } }
    }
    let start = http::net_clock_ms();
    var ping: u8[>..] = [];
    http::h2_write_ping(ping, "12345678", false);
    var buf: u8[READ] = [0; READ];
    var tick = 0;
    while http::net_clock_ms() - start < RUN_MS {
        sleep_ms(TICK_MS);
        tick++;
        for &c in clients {
            if c.kind >= SLOW {
                var got = 0;
                while got < READ {
                    let n = http::recv(c.s, buf[..READ - got]);
                    guard n > 0 else { break; }
                    got += n;
                }
            }
            if tick % 4 == 0 && c.out.len == 0 && (c.kind == PINGED || c.kind == CONTROL || c.kind == QUIET_PINGED) {
                write(c, ping);
            }
            push(c);
        }
    }
    var ends: u8[..32][2] = [[], []];
    for k in 2 { ends[k].append(look(port + 2 * k as i32)); }
    print("serve_epoll h2c, TLS; serve h2c, TLS. A client that");
    for kind in KINDS {
        var line = str("  ", NAMES[kind], ":");
        for k in 4 {
            let end = ends[k / 2][2 * kind + k % 2];
            format(line, if k == 0 { " " } else { ", " },
                   if end == '-' { "open" } else if end == 'e' { "closed early" } else if kind == LATE { "closed after idle_ms" } else { "closed" });
        }
        print(line);
    }
    for &c in clients {
        if c.secure { tls::free(c.conn); }
        http::hangup(c.s);
    }
    http::stop();
    thread_wait(a);
    thread_wait(b);
    tls::free(sctx);
    tls::free(cctx);
}
