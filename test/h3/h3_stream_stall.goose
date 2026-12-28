// An HTTP/3 response its client holds for write_ms is reset with
// H3_REQUEST_CANCELLED, on serve, its emulated ring, and serve_epoll, whatever
// moves beside it, here an upload that keeps coming and is answered: one
// begun, whose handler gets CLOSED; ones written whole that the stream's
// window or the connection's holds, with no call; and one whose packets alone
// the client doesn't acknowledge. A response whose window opens a byte every
// 500 ms isn't reset, nor one that waits with nothing unsent, nor two that
// share a connection window the client opens 16 KiB at a time, nor eight that
// share the congestion window of a client that answers every 400 ms: all of
// those move. Every connection runs at once.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.quic;
import http.tls;
import http.h3;

let WRITE_MS = 1000;
// The upload ends after the sweeps that reset, with time to spare, and the
// run after its answer.
let UPLOAD_MS = 5000;
let RUN_MS = 7000;
let TICK_MS = 100;
let UPLOAD = 400;
// What SLOW's client takes between two answers at most: it opens the
// connection's window by what came, so that no speed of the server's shuts it
// for good, and its socket's buffer holds this much.
let SLOW_CREDIT = 2 << 20;

let BEGUN = 0;
let WHOLE = 1;
let CONN = 2;
let SHUNNED = 3;
let TRICKLE = 4;
let WAITING = 5;
let SHARED = 6;
let SLOW = 7;
let KINDS = 8;
let NAMES = [
    "begun, held by its stream's window",
    "whole, held by its stream's window",
    "whole, held by the connection's window",
    "begun, its packets not acknowledged",
    "begun, its window opened a byte every 500 ms",
    "begun, waiting with nothing unsent",
    "two, the connection's window opened 16 KiB every 200 ms",
    "eight, answered every 400 ms",
];

struct St { kind: i64 = -1 }

// How many of each kind's exchanges got CLOSED, the worker's.
var closed: i64[KINDS] = [0; KINDS];

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::CLOSED {
        if st.kind >= 0 { closed[st.kind]++; }
        return;
    }
    if ev.kind == http::REQUEST {
        if ev.req.target == "/closed" {
            var line: u8[>..] = [];
            for n in closed { line.push(('0' + n) as! u8); }
            http::respond(out, 200, "text/plain", line);
            return;
        }
        if ev.req.target == "/count" { return; }
        let kind, ok = parse_int(ev.req.target[1..]);
        assert(ok);
        st.kind = kind;
        if kind == WHOLE || kind == CONN {
            var body: u8[>..] = [];
            body.resize(1000000, 'w');
            http::respond(out, 200, "text/plain", body);
            return;
        }
        http::begin(out, 200, -1);
        http::send(out, "begun");
        if kind == WAITING { http::later(out, 60000); }
        return;
    }
    if ev.kind == http::MORE {
        var piece: u8[>..] = [];
        piece.resize(1000, 'm');
        http::send(out, piece);
    }
    if ev.kind == http::END && st.kind < 0 { http::respond(out, 200, "text/plain", "counted"); }
}

thread_fn worker(cfg: http::Config, ctx: tls::Context, epoll: bool) {
    var t = http::tls_server(ctx);
    var q = http::h3_server(St { .. });
    let e = if epoll { http::serve_epoll(cfg, St { .. }, t, q) { ev, st, out => handle(ev, st, out); } }
            else { http::serve(cfg, St { .. }, t, q) { ev, st, out => handle(ev, st, out); } };
    if e.code != 0 { http::report(e); }
    http::release(t);
}

fn responses(kind: i64) -> i64 { if kind == SHARED { 2 } else if kind == SLOW { 8 } else { 1 } }

fn open(ctx: tls::Context, port: i32, kind: i64) -> h3client::Client {
    var hello = h3client::Hello { window: 1 << 24, .. };
    if kind == BEGUN || kind == WHOLE || kind == TRICKLE { hello.window = 100; }
    if kind == CONN || kind == SHARED { hello.credit = 5000; }
    if kind == SLOW { hello.credit = SLOW_CREDIT; }
    var c = h3client::connected(ctx, port, hello);
    c.skim = true;
    if kind == SHUNNED { c.shun = 0; }
    for i in responses(kind) { h3client::request(c, 4 * i, "GET", str("/", kind)); }
    h3client::request(c, UPLOAD, "POST", "/count", false);
    // Past what's gathered, so that it's called.
    h3client::body(c, UPLOAD, 'u', 20000, false);
    return c;
}

fn tick(c: h3client::Client&, kind: i64, n: i64) {
    if kind != SLOW || n % 4 == 0 { h3client::take(c, 0); }
    guard !c.closed else { return; }
    if kind == SLOW && n % 4 == 0 {
        var came = 0;
        for &g in c.streams { came += g.len; }
        h3client::open_window(c, -1, came + SLOW_CREDIT);
    }
    if n * TICK_MS <= UPLOAD_MS { h3client::body(c, UPLOAD, 'u', 10, n * TICK_MS == UPLOAD_MS); }
    if kind == TRICKLE && n % 5 == 0 { h3client::open_window(c, 0, 100 + n / 5); }
    if kind == SHARED && n % 2 == 0 { h3client::open_window(c, -1, 5000 + n / 2 * 16384); }
}

fn describe(c: h3client::Client&, kind: i64, closes: u8) -> u8[>..] {
    var line: u8[>..] = [];
    var reset = 0;
    var moved = 0;
    for i in responses(kind) {
        let g .= h3client::stream(c, 4 * i);
        if g.reset == http::H3_REQUEST_CANCELLED { reset++; }
        else if g.reset >= 0 { format(line, "reset ", g.reset, ", "); }
        if g.len > 5000 { moved++; }
    }
    format(line, "reset ", reset, " of ", responses(kind), ", CLOSED ", closes - '0');
    if kind == SHARED || kind == SLOW { format(line, ", moved ", moved); }
    line.append(if h3client::stream(c, UPLOAD).fin { ", upload answered" } else { ", upload not answered" });
    if c.closed { format(line, ", closed ", c.code); }
    return line;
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
    let ctx, made = tls::server(chain, key, ["h3"]);
    assert(made);
    let port = check::ports(3);
    let names = ["serve", "serve, emulated", "serve_epoll"];
    var threads: i64[>..]              = [];
    var cs:      h3client::Client[>..] = [];
    for name, i in names {
        let cfg = http::Config { address: "127.0.0.1", port: port + i as i32, tls: true, h3: true, workers: 1, write_ms: WRITE_MS,
                                 max_body: 1 << 30, mail_slots: 16, max_waiting: 16, emulate_ring: i == 1, .. };
        http::exit_on_error(http::open_listeners(cfg));
        threads.push(thread_spawn(worker, cfg, ctx, i == 2));
        for kind in KINDS { cs.push(open(ctx, port + i as i32, kind)); }
    }
    let start = http::net_clock_ms();
    var n = 0;
    while n * TICK_MS < RUN_MS {
        n++;
        sleep_ms(max(start + n * TICK_MS - http::net_clock_ms(), 0));
        for i in cs.len { tick(cs[i], i % KINDS, n); }
    }
    for name, i in names {
        var asks = h3client::connected(ctx, port + i as i32, h3client::Hello { .. });
        let closes = h3client::get(asks, 0, "/closed");
        h3client::leave(asks);
        h3client::close(asks);
        print(name, ":");
        for kind in KINDS { print("  ", NAMES[kind], ": ", describe(cs[i * KINDS + kind], kind, closes[4 + kind])); }
    }
    http::stop();
    for &c in cs {
        if !c.closed { h3client::leave(c); }
        h3client::close(c);
    }
    for t in threads { thread_wait(t); }
    tls::free(ctx);
}
