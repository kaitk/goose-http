// A response cut over TLS (http::cut) ends the connection without
// close_notify, so that a client reading to the close can tell a truncation
// from a whole body (RFC 8446 §6.1), with a Content-Length and chunked; a
// whole response whose connection closes ends with close_notify. Over h2 the
// cut resets the stream, and the connection answers the next. On serve's ring (io_uring
// where there is one), the emulated ring, and serve_epoll.
// Windows lacks serve_epoll, and IOCP has no TLS.
import std;
import http from "../../";
import http.hpack;
import http.h2frame;
import tls from "github.com/kaitk/goose-tls@v0.0.10";
import http.tls;

fn handle(ev: http::Event, st: bool&, out: http::Reply) {
    guard ev.kind == http::REQUEST else { return; }
    if ev.req.target == "/whole" {
        http::respond(out, 200, "text/plain", "hello");
    } else {
        http::begin(out, 200, if ev.req.target == "/cut-chunked" { -1 } else { 10 });
        http::send(out, "hello");
        http::cut(out);
    }
}

let EPOLL = 0;
let RING = 1;
let EMULATED = 2;

thread_fn worker(cfg: http::Config, ctx: tls::Context, loop_kind: i64) {
    var server = http::tls_server(ctx);
    let e = if loop_kind == EPOLL {
        http::serve_epoll(cfg, false, server) { ev, st, out => handle(ev, st, out); }
    } else {
        var ring = cfg;
        ring.emulate_ring = loop_kind == EMULATED;
        http::serve(ring, false, server) { ev, st, out => handle(ev, st, out); }
    };
    http::release(server);
    if e.code != 0 { http::report(e); }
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

// Sends what c has to send on s.
fn flush(s: http::Socket, c: tls::Conn) {
    var buf: u8[16384] = [0; 16384];
    loop {
        let n = tls::drain(c, buf);
        guard n > 0 else { break; }
        assert(http::send_all(s, buf[..n], 1000).code == 0);
    }
}

struct Client { s: http::Socket, conn: tls::Conn }

// A TLS connection to port that has sent out over protocol.
fn open(port: i32, protocol: const u8[:], chain: const u8[:], out: const u8[:]) -> Client {
    let ctx, ok = tls::client_trusting(chain, [protocol]);
    assert(ok);
    let c = Client { s: dial(port), conn: tls::connect(ctx, "localhost") };
    tls::free(ctx);
    var buf: u8[16384] = [0; 16384];
    loop {
        let r = tls::handshake(c.conn);
        flush(c.s, c.conn);
        guard r == tls::WANT_INPUT else { break; }
        let n = http::recv(c.s, buf, 5000);
        assert(n > 0);
        tls::feed(c.conn, buf[..n]);
    }
    assert(tls::write(c.conn, out) == out.len);
    flush(c.s, c.conn);
    return c;
}

let NOTIFIED = 1;
let ENDED = 0;      // the socket's end, without close_notify
let QUIET = -1;     // nothing new for the time given, or a failed recv

// What the server sends on c, appended to got, until close_notify, the
// socket's end, or ms with nothing new.
fn take(c: Client, got: u8[>..]&, ms: i64) -> i64 {
    var buf:  u8[16384] = [0; 16384];
    var wire: u8[16384] = [0; 16384];
    loop {
        let n = tls::read(c.conn, buf);
        if n > 0 {
            got.append(buf[..n]);
            continue;
        }
        if n == tls::CLOSED { return NOTIFIED; }
        assert(n == tls::WANT_INPUT);
        let m = http::recv(c.s, wire, ms);
        if m == 0 { return ENDED; }
        guard m > 0 else { return QUIET; }
        assert(tls::feed(c.conn, wire[..m]) == m);
    }
}

fn ending(e: i64) -> const u8[:] {
    return if e == NOTIFIED { "close_notify" } else if e == ENDED { "the socket's end without close_notify" }
           else { "no end" };
}

fn h1(port: i32, chain: const u8[:], label: const u8[:], target: const u8[:], close: bool) {
    let request = str("GET ", target, " HTTP/1.1\r\nHost: localhost\r\n", if close { "Connection: close\r\n" } else { "" },
                      "\r\n");
    var c = open(port, "http/1.1", chain, request);
    var got: u8[>..] = [];
    let e = take(c, got, 5000);
    let body = got[find(got, "\r\n\r\n") + 4..];
    print("  ", label, ": ", got[..find(got, "\r\n")], ", ", body.len, " bytes of body, then ", ending(e));
    tls::free(c.conn);
    http::hangup(c.s);
}

// The first frame of kind on stream id in got's whole frames: the first 4
// bytes of its payload as a number, or -1 for none.
fn frame(got: const u8[:], kind: u8, id: i64) -> i64 {
    var i = 0;
    while i + 9 <= got.len {
        let len = number(got[i..i + 3]);
        guard i + 9 + len <= got.len else { break; }
        if got[i + 3] == kind && number(got[i + 5..i + 9]) % 0x80000000 == id {
            return if len >= 4 { number(got[i + 9..i + 13]) } else { 0 };
        }
        i += 9 + len;
    }
    return -1;
}

// bytes as a big-endian number.
fn number(bytes: const u8[:]) -> i64 {
    var n = 0;
    for b in bytes { n = n * 256 + b; }
    return n;
}

fn get(out: u8[>..]&, enc: http::HpackTable&, id: i64, path: const u8[:]) {
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", "GET");
    http::hpack_encode(enc, fb, ":scheme", "https");
    http::hpack_encode(enc, fb, ":path", path);
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, id, fb, true);
}

// Takes from c into got until stream id has a frame of kind, or the
// connection ends, or 5 s pass.
fn until_frame(c: Client, got: u8[>..]&, kind: u8, id: i64) -> i64, i64 {
    let until = http::net_clock_ms() + 5000;
    var e = QUIET;
    while frame(got, kind, id) < 0 && e == QUIET && http::net_clock_ms() < until { e = take(c, got, 100); }
    return frame(got, kind, id), e;
}

// A cut stream is reset, and the connection answers the next.
fn h2(port: i32, chain: const u8[:]) {
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { .. });
    var enc = http::hpack_table();
    get(out, enc, 1, "/cut");
    var c = open(port, "h2", chain, out);
    var got: u8[>..] = [];
    let code, e = until_frame(c, got, http::H2_RST_STREAM, 1);
    out.clear();
    get(out, enc, 3, "/whole");
    assert(tls::write(c.conn, out) == out.len);
    flush(c.s, c.conn);
    let answered, e3 = until_frame(c, got, http::H2_HEADERS, 3);
    print("  h2: RST_STREAM ", code, ", then ", if answered >= 0 { "stream 3 answered" } else { "stream 3 unanswered" },
          if e == QUIET && e3 == QUIET { "" } else { ", and an end" });
    tls::free(c.conn);
    http::hangup(c.s);
}

fn run(loop_kind: i64, port: i32, ctx: tls::Context, chain: const u8[:]) {
    print(["serve_epoll", "serve", "serve, emulated"][loop_kind]);
    let cfg = http::Config { address: "127.0.0.1", port: port, tls: true, workers: 1, .. };
    let w = thread_spawn(worker, cfg, ctx, loop_kind);
    h1(port, chain, "cut, with a length", "/cut", false);
    h1(port, chain, "cut, chunked", "/cut-chunked", false);
    h1(port, chain, "whole, Connection: close", "/whole", true);
    h2(port, chain);
    http::stop();
    thread_wait(w);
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
    let ctx, ok = tls::server(chain, key, ["h2", "http/1.1"]);
    assert(ok);
    // Below the ephemeral ports (32768 up), where another test's client blocks the bind.
    let port = 20000 + (random_seed() % 9000) as i32;
    run(EPOLL, port, ctx, chain);
    run(RING, port + 1, ctx, chain);
    run(EMULATED, port + 2, ctx, chain);
    tls::free(ctx);
}
