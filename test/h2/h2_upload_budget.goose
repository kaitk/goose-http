// What h2 uploads hold counts against Config.memory_budget, on every loop, with a
// worker's share of 12 MiB: the DATA of a stream whose handler waits, up to its
// window, and of a body gathered for its REQUEST. The connection's credit goes
// back as DATA comes, so one connection may hold 128 windows, 8 MiB. Past the
// share, the connection charged longest is reset, its handlers given CLOSED, and
// what's held goes with the connections. A connection whose next piece doesn't
// fit is reset, and gives back what it had, so that the next one may have the
// whole share.
// Windows lacks serve_epoll.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;

let MIB:   i64 = 1048576;
let SHARE: i64 = 12 * MIB;
let N = 128;
let WINDOW = 65535;
// The windows that fill the share, but for 192 bytes.
let FULL = 192;
// All of a body that's gathered, but its end.
let GATHERED = 8192;
let CHUNK = 16384;
let WAIT_MS = 5000;

struct St {}

var closes = 0;

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::CLOSED { closes++; }
    guard ev.kind == http::REQUEST else { return; }
    if ev.req.target == "/stats" { http::respond(out, 200, "text/plain", str(http::blocked_held, " ", closes, " .")); }
    else { http::later(out, 120000); }
}

thread_fn worker(cfg: http::Config, kind: i64) {
    var own = cfg;
    own.emulate_ring = kind == 2;
    http::exit_on_error(if kind == 0 { http::serve_epoll(own, St { .. }) { ev, st, out => handle(ev, st, out); } }
                        else { http::serve(own, St { .. }) { ev, st, out => handle(ev, st, out); } });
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

fn request(out: u8[>..]&, enc: http::HpackTable&, id: i64, path: const u8[:]) {
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", "POST");
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", path);
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, id, fb, false);
}

// A connection: what it may still send, and what it read, not yet parsed.
struct Client { s: http::Socket, credit: i64 = http::H2_INITIAL_WINDOW, pend: u8[32768] = [0; 32768], plen: i64 = 0, ended: bool = false }

// One with n requests, streams 0 on, whose bodies are to come.
fn open(port: i32, n: i64) -> Client {
    var c = Client { s: dial(port) };
    var enc = http::hpack_table();
    defer http::hpack_free(enc);
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { .. });
    for i in n { request(out, enc, 2 * i + 1, "/wait"); }
    assert(http::send_all(c.s, out, 1000).code == 0);
    return c;
}

// Reads the connection's credit, waiting for some.
fn read(c: Client&, ms: i64 = WAIT_MS) {
    let r = http::recv(c.s, c.pend[c.plen..], ms);
    guard r > 0 else {
        c.ended = r != -http::ETIMEDOUT;
        return;
    }
    c.plen += r;
    var used = 0;
    loop {
        let f, size, err = http::h2_parse(c.pend[used..c.plen], http::H2_MAX_FRAME_SIZE);
        guard size > 0 else { break; }
        used += size;
        if f.kind == http::H2_WINDOW_UPDATE && f.stream == 0 { c.credit += f.increment; }
    }
    let rest = c.plen - used;
    for i in rest { c.pend[i] = c.pend[used + i]; }
    c.plen = rest;
}

// Sends n more bytes of stream i's body.
fn put(c: Client&, i: i64, n: i64) {
    var piece: u8[>..] = [];
    piece.resize(CHUNK, 'u');
    var left = n;
    while left > 0 && !c.ended {
        let k = min(min(left, CHUNK), c.credit);
        if k == 0 {
            read(c);
            continue;
        }
        var out: u8[>..] = [];
        http::h2_write_data(out, 2 * i + 1, piece[..k], false);
        if http::send_all(c.s, out, 1000).code != 0 { c.ended = true; }
        left -= k;
        c.credit -= k;
    }
}

// A connection that sends size bytes on each of n streams, and ends none.
fn upload(port: i32, n: i64, size: i64) -> Client {
    var c = open(port, n);
    for i in n { put(c, i, size); }
    return c;
}

// Whether the server ends c. macOS can lose a reset under load, and gives
// another for what comes after it: a PING, which an open connection answers.
fn over(c: Client&) -> bool {
    let by = http::net_clock_ms() + WAIT_MS;
    var ping: u8[>..] = [];
    http::h2_write_ping(ping, "12345678", false);
    while !c.ended && http::net_clock_ms() < by {
        read(c, 200);
        if !c.ended && http::send_all(c.s, ping, 1000).code != 0 { c.ended = true; }
    }
    return c.ended;
}

// What's charged, and the CLOSEDs so far, asked over HTTP/1.1.
fn look(port: i32) -> i64[..2] {
    var s = dial(port);
    assert(http::send_all(s, "GET /stats HTTP/1.1\r\nHost: x\r\n\r\n", 1000).code == 0);
    var got: u8[>..]  = [];
    var buf: u8[4096] = [0; 4096];
    while find(got, " .") < 0 {
        let n = http::recv(s, buf, WAIT_MS);
        assert(n > 0);
        got.append(buf[..n]);
    }
    http::hangup(s);
    var all: i64[..2] = [];
    for w in words(got[find(got, "\r\n\r\n") + 4..]) {
        let n, ok = parse_int(w);
        if ok { all.push(n); }
    }
    return all;
}

// Whether the worker comes to charge from low to high bytes.
fn charged(port: i32, low: i64, high: i64) -> bool {
    let by = http::net_clock_ms() + WAIT_MS;
    loop {
        let held = look(port)[0];
        if held >= low && held <= high { return true; }
        guard http::net_clock_ms() < by else { return false; }
        sleep_ms(20);
    }
}

fn run(port: i32) {
    var a = upload(port, N, WINDOW);
    print("  one connection's held bodies: charged ", charged(port, N * WINDOW, N * WINDOW));
    var b = upload(port, N, WINDOW);
    let within = charged(port, N * WINDOW, N * WINDOW);
    print("  another's: only its own charged ", within, ", the first ended ", over(a), ", CLOSED ", look(port)[1]);
    http::hangup(a.s);
    http::hangup(b.s);
    print("  gone: charged nothing ", charged(port, 0, 0));
    var c = upload(port, N, GATHERED);
    print("  bodies being gathered: charged ", charged(port, N * GATHERED, N * GATHERED));
    http::hangup(c.s);
    print("  gone: charged nothing ", charged(port, 0, 0));
    // The first body's first piece, then others until its second doesn't fit.
    let was = look(port)[1];
    var d = open(port, FULL + 1);
    put(d, 0, CHUNK);
    for i in 1..FULL { put(d, i, WINDOW); }
    put(d, FULL, 40000);
    let most = CHUNK + (FULL - 1) * WINDOW + 40000;
    let had = charged(port, most, most);
    put(d, 0, CHUNK);
    print("  a body's second piece that doesn't fit: charged before ", had, ", ended ", over(d), ", CLOSED ", look(port)[1] - was,
          ", charged nothing ", charged(port, 0, 0));
    http::hangup(d.s);
    var e = upload(port, FULL, WINDOW);
    print("  one connection has the whole share after: ", charged(port, FULL * WINDOW, SHARE));
    http::hangup(e.s);
    print("  gone: charged nothing ", charged(port, 0, 0));
}

fn main() {
    http::budget_share_set(SHARE);
    defer http::budget_share_set(http::BUDGET_UNSET);
    let names = ["serve_epoll", "serve", "serve, emulated"];
    let kinds = check::loops();
    let port = check::ports(kinds.len as i32);
    var ids: i64[>..] = [];
    for kind, k in kinds {
        ids.push(thread_spawn(worker, http::Config { address: "127.0.0.1", port: port + k as i32, workers: 1, mail_slots: 256, h2_max_streams: 256,
                                                     max_waiting: 1024, .. }, kind));
    }
    for kind, k in kinds {
        print(names[kind]);
        run(port + k as i32);
    }
    http::stop();
    for id in ids { thread_wait(id); }
}
