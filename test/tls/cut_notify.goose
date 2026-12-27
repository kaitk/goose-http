// A response cut over TLS (http::cut), or left unfinished, ends the
// connection without close_notify, so that a client reading to the close can
// tell a truncation from a whole body (RFC 8446 §6.1): a cut with a
// Content-Length, a chunked one, one with a request pipelined after it, an
// HTTP/1.0 body that ends with the connection at a MORE that does nothing,
// or with a file that ends early, and one open at the stop that ends the
// loop. A whole response whose connection closes ends with close_notify,
// alone or after a keep-alive one. Over h2 a cut, and a file that ends
// early, reset the stream, and the connection answers the next. On serve's
// ring (io_uring where there is one), the emulated ring, and serve_epoll.
// Windows lacks serve_epoll, and IOCP has no TLS.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;
import tls from "github.com/kaitk/goose-tls@05807d55ed493c47ff70e686040b8aac9680e09f";
import http.tls;

let NAME = "test_cut_notify.tmp";

// A MORE does nothing: /stall's, which the loop then closes as stalled.
fn handle(ev: http::Event, st: bool&, out: http::Reply) {
    guard ev.kind == http::REQUEST else { return; }
    if ev.req.target == "/whole" {
        http::respond(out, 200, "text/plain", "hello");
    } else if ev.req.target == "/file" {
        // A file 10 bytes long, sent as if it held 20, at once: the read
        // falls short.
        let f, status = http::open_file(NAME);
        assert(status == 200);
        var body = http::FileBody { fd: f.fd, off: 0, left: 20 };
        http::begin(out, 200, -1);
        http::send(out, "hello");
        assert(!http::send_file(out, body));
        http::end(out);
    } else if ev.req.target == "/stall" || ev.req.target == "/hang" {
        // On HTTP/1.0, a body that ends with the connection.
        http::begin(out, 200, -1);
        http::send(out, "hello");
        if ev.req.target == "/hang" { http::later(out, 60000); }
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

fn get1(target: const u8[:], version: const u8[:], close: bool) -> u8[>..] {
    var r: u8[>..] = [];
    r.append(str("GET ", target, " HTTP/", version, "\r\nHost: localhost\r\n"));
    if close { r.append("Connection: close\r\n"); }
    r.append("\r\n");
    return r;
}

// Sends request, and says what came back: the responses, the last one's
// status and body, and how the connection ended.
fn h1(port: i32, chain: const u8[:], label: const u8[:], request: const u8[:]) {
    var c = open(port, "http/1.1", chain, request);
    var got: u8[>..] = [];
    let e = take(c, got, 5000);
    say(label, got, e);
    tls::free(c.conn);
    http::hangup(c.s);
}

fn say(label: const u8[:], got: const u8[:], e: i64) {
    var n = 0;
    var last = 0;
    var from = 0;
    loop {
        let at = find(got[from..], "HTTP/1.1 ");
        guard at >= 0 else { break; }
        n++;
        last = from + at;
        from = last + 1;
    }
    let rest = got[last..];
    let body = rest[find(rest, "\r\n\r\n") + 4..];
    print("  ", label, ": ", n, if n == 1 { " response, " } else { " responses, " }, rest[..find(rest, "\r\n")],
          ", ", body.len, " bytes of body, then ", ending(e));
}

// A connection whose response waits, open, and into got what came of it.
fn hanging(port: i32, chain: const u8[:], got: u8[>..]&) -> Client {
    var c = open(port, "http/1.1", chain, get1("/hang", "1.0", false));
    let until = http::net_clock_ms() + 5000;
    while find(got, "hello") < 0 {
        assert(http::net_clock_ms() < until);
        assert(take(c, got, 100) == QUIET);
    }
    return c;
}

// What c, open at the stop that ends its loop, got by its end.
fn ended(name: const u8[:], c: Client&, got: u8[>..]&) {
    let e = take(c, got, 5000);
    say(name, got, e);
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

// On stream id, a GET of path, and what came of it: RST_STREAM's code, or
// "answered" for HEADERS.
fn ask(c: Client, enc: http::HpackTable&, got: u8[>..]&, id: i64, path: const u8[:]) -> u8[>..], i64 {
    var out: u8[>..] = [];
    get(out, enc, id, path);
    assert(tls::write(c.conn, out) == out.len);
    flush(c.s, c.conn);
    let until = http::net_clock_ms() + 5000;
    var e = QUIET;
    while frame(got, http::H2_RST_STREAM, id) < 0 && frame(got, http::H2_HEADERS, id) < 0 && e == QUIET &&
          http::net_clock_ms() < until {
        e = take(c, got, 100);
    }
    let code = frame(got, http::H2_RST_STREAM, id);
    return if code >= 0 { str("RST_STREAM ", code) } else if frame(got, http::H2_HEADERS, id) >= 0 { str("answered") }
           else { str("nothing") }, e;
}

// A cut stream, and one whose file ends early, are reset, and the
// connection answers the next.
fn h2(port: i32, chain: const u8[:]) {
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { .. });
    var c = open(port, "h2", chain, out);
    var enc = http::hpack_table();
    var got: u8[>..] = [];
    var ended = false;
    let paths = ["/cut", "/whole", "/file", "/whole"];
    for i in paths.len {
        let p = paths[i];
        let what, e = ask(c, enc, got, 1 + 2 * i, p);
        ended = ended || e != QUIET;
        print("  h2 ", p, ": ", what);
    }
    if ended { print("  h2: the connection ended"); }
    tls::free(c.conn);
    http::hangup(c.s);
}

let NAMES = ["serve_epoll", "serve", "serve, emulated"];

fn start(loop_kind: i64, port: i32, ctx: tls::Context) -> i64 {
    let cfg = http::Config { address: "127.0.0.1", port: port, tls: true, workers: 1, grace_ms: 300, mail_slots: 64,
                             max_waiting: 64, .. };
    return thread_spawn(worker, cfg, ctx, loop_kind);
}

fn run(loop_kind: i64, port: i32, chain: const u8[:]) {
    print(NAMES[loop_kind]);
    h1(port, chain, "cut, with a length", get1("/cut", "1.1", false));
    h1(port, chain, "cut, chunked", get1("/cut-chunked", "1.1", false));
    var piped = get1("/cut", "1.1", false);
    piped.append(get1("/whole", "1.1", false));
    h1(port, chain, "cut, a request pipelined after it", piped);
    h1(port, chain, "whole, Connection: close", get1("/whole", "1.1", true));
    var two = get1("/whole", "1.1", false);
    two.append(get1("/whole", "1.1", true));
    h1(port, chain, "whole, then whole with Connection: close", two);
    h1(port, chain, "HTTP/1.0, a MORE that does nothing", get1("/stall", "1.0", false));
    h1(port, chain, "HTTP/1.0, a file that ends early", get1("/file", "1.0", false));
    h2(port, chain);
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
    assert(write_file(NAME, "0123456789"));
    defer assert(delete_file(NAME));
    let port = check::ports(3);
    let kinds = [EPOLL, RING, EMULATED];
    var w: i64[>..] = [];
    for kind, i: i32 in kinds { w.push(start(kind, port + i, ctx)); }
    for kind, i: i32 in kinds { run(kind, port + i, chain); }
    print("open at the stop");
    var got0: u8[>..] = [];
    var got1: u8[>..] = [];
    var got2: u8[>..] = [];
    var c0 = hanging(port, chain, got0);
    var c1 = hanging(port + 1, chain, got1);
    var c2 = hanging(port + 2, chain, got2);
    http::stop();
    ended(NAMES[EPOLL], c0, got0);
    ended(NAMES[RING], c1, got1);
    ended(NAMES[EMULATED], c2, got2);
    for t in w { thread_wait(t); }
    tls::free(ctx);
}
