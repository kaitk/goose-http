// Config.max_trusted and trust: of 12 connections, strangers who say nothing,
// stop in a head, name a body, or stop in a TLS handshake, and who come back
// at once, take what the handler hasn't marked and no more. Their limits are
// 30 s, so only their giving way makes room. Meanwhile a marked connection
// answers every request, an idle one, over HTTP/1.1, TLS and h2c, is there
// after the flood, and new clients get in. A connection whose client the
// handler no longer knows, or whose mark it takes off, gives way. On
// serve_epoll, serve's ring, and the emulated ring; on Windows without TLS, and
// with HTTP/1.1 and h2c on one port.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;

let STRANGERS = 40;

// The worker knows paths that end in known, and in once until /revoke/known.
var revoked = false;

fn handle(ev: http::Event, out: http::Reply) {
    guard ev.kind == http::REQUEST else { return; }
    let t = ev.req.target;
    if t == "/revoke/known" { revoked = true; }
    guard ends_with(t, "known") || ends_with(t, "once") && !revoked else {
        http::respond(out, 401, "text/plain", "");
        return;
    }
    var marked = out.trust();
    if starts_with(t, "/off") { marked = out.trust(false); }
    http::respond(out, 200, "text/plain", str(marked));
}

let EPOLL = 0;
let RING = 1;
let EMULATED = 2;

thread_fn worker(cfg: http::Config, ctx: tls::Context, loop_kind: i64) {
    var server = http::tls_server(ctx);
    let e = if loop_kind == EPOLL {
        http::serve_epoll(cfg, false, server) { ev, st, out => handle(ev, out); }
    } else {
        var ring = cfg;
        ring.emulate_ring = loop_kind == EMULATED;
        http::serve(ring, false, server) { ev, st, out => handle(ev, out); }
    };
    http::exit_on_error(e);
    http::release(server);
}

fn dial(port: i32) -> http::Socket {
    for i in 500 {
        let s, e = http::connect("127.0.0.1", port, 5000);
        if e.code == 0 { return s; }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
}

// Where the server at port serves TLS, or on Windows HTTP/1.1.
fn second(port: i32) -> i32 { return if check::on_windows() { port } else { port + 1 }; }

// A stranger of kind k at port, which its server's TLS listener follows. One
// that doesn't connect, as once the server stops, has a socket that's closed.
fn stranger(port: i32, k: i64) -> http::Socket {
    let s, e = http::connect("127.0.0.1", if k % 5 < 3 { port } else { second(port) }, 1000);
    guard e.code == 0 else { return s; }
    if k % 5 == 1 { http::send_all(s, "GET /known HTTP/1.1\r\nHo", 1000); }
    if k % 5 == 2 { http::send_all(s, "POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n", 1000); }
    if k % 5 == 4 {
        let ctx, ok = tls::client(["http/1.1"]);
        assert(ok);
        let c = tls::connect(ctx, "localhost");
        tls::handshake(c);
        var buf: u8[4096] = [0; 4096];
        let n = tls::drain(c, buf);
        http::send_all(s, buf[..n], 1000);
        tls::free(c);
        tls::free(ctx);
    }
    return s;
}

thread_fn strangers(port: i32) {
    var all: http::Socket[>..] = [];
    var buf: u8[4096]          = [0; 4096];
    for k in STRANGERS { all.push(stranger(port, k)); }
    while http::stops() == 0 {
        for &s, k in all {
            let n = http::recv(s, buf);
            if n > 0 || n == -http::EAGAIN || n == -http::EINTR { continue; }
            http::hangup(s);
            s = stranger(port, k);
        }
        sleep_ms(20);
    }
    for &s in all { http::hangup(s); }
}

struct Client { s: http::Socket, conn: tls::Conn = tls::Conn { .. }, secure: bool = false }

fn flush(c: Client&) -> bool {
    var buf: u8[16384] = [0; 16384];
    loop {
        let n = tls::drain(c.conn, buf);
        guard n > 0 else { return true; }
        if http::send_all(c.s, buf[..n], 5000).code != 0 { return false; }
    }
}

// Asks c for path, and gives the answer's status and body, or "gone".
fn ask(c: Client&, path: const u8[:]) -> u8[>..] {
    var got: u8[>..]   = [];
    var buf: u8[16384] = [0; 16384];
    let gone: u8[>..] = "gone";
    var req: u8[>..] = [];
    format(req, "GET ", path, " HTTP/1.1\r\nHost: localhost\r\n\r\n");
    if c.secure {
        loop {
            let r = tls::handshake(c.conn);
            guard flush(c) else { return gone; }
            guard r == tls::WANT_INPUT else { break; }
            let n = http::recv(c.s, buf, 20000);
            guard n > 0 else { return gone; }
            tls::feed(c.conn, buf[..n]);
        }
        tls::write(c.conn, req);
        guard flush(c) else { return gone; }
    } else {
        guard http::send_all(c.s, req, 5000).code == 0 else { return gone; }
    }
    loop {
        let end = find(got, "\r\n\r\n");
        if end >= 0 && (find(got, "Content-Length: 0") >= 0 || got.len > end + 4) {
            var out: u8[>..] = [];
            format(out, got[9..12], " ", got[end + 4..]);
            return out;
        }
        let n = http::recv(c.s, buf, 20000);
        guard n > 0 else { return gone; }
        if c.secure {
            var plain: u8[16384] = [0; 16384];
            tls::feed(c.conn, buf[..n]);
            loop {
                let k = tls::read(c.conn, plain);
                guard k > 0 else { break; }
                got.append(plain[..k]);
            }
        } else {
            got.append(buf[..n]);
        }
    }
}

fn open(port: i32, chain: const u8[:]) -> Client {
    guard chain.len > 0 && !check::on_windows() else { return Client { s: dial(port), .. }; }
    let ctx, ok = tls::client_trusting(chain, ["http/1.1"]);
    assert(ok);
    let c = Client { s: dial(port + 1), conn: tls::connect(ctx, "localhost"), secure: true };
    tls::free(ctx);
    return c;
}

// A client that comes until it's let in, as one does whose connection gave
// way during its handshake: the answer, and how many times it came.
fn enter(port: i32, chain: const u8[:]) -> Client {
    for i in 20 {
        var c = open(port, chain);
        if ask(c, "/known") == "200 true" { return c; }
        http::hangup(c.s);
    }
    assert(false);
    return open(port, chain);
}

// The request of an h2c client's stream id, and whether the server answered it
// with a body of true.
fn ask_h2(s: http::Socket, enc: http::HpackTable&, id: i64) -> bool {
    var out: u8[>..] = [];
    if id == 1 {
        out.append(http::H2_PREFACE);
        http::h2_write_settings(out, http::H2Settings { .. });
    }
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", "GET");
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", "/known");
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, id, fb, true);
    guard http::send_all(s, out, 5000).code == 0 else { return false; }
    var got: u8[>..]   = [];
    var buf: u8[16384] = [0; 16384];
    while find(got, "true") < 0 {
        let n = http::recv(s, buf, 20000);
        guard n > 0 else { return false; }
        got.append(buf[..n]);
    }
    return true;
}

// Waits for the flood, which ends at the stop.
thread_fn run(by: i64, port: i32, chain: u8[>..]) {
    var busy = enter(port, "");
    var idle = enter(port, "");
    var idle_tls = enter(port, chain);
    let h2 = dial(if check::on_windows() { port } else { port + 2 });
    var enc = http::hpack_table();
    check::say(str("  before: ", ask(busy, "/known"), ", h2c ", ask_h2(h2, enc, 1)));
    var fifth = open(port, "");
    check::say(str("  past max_trusted: ", ask(fifth, "/known")));
    http::hangup(fifth.s);
    let flood = thread_spawn(strangers, port);
    sleep_ms(200);
    var good = 0;
    for i in 100 {
        if ask(busy, "/known") == "200 true" { good++; }
        sleep_ms(20);
    }
    check::say(str("  a marked connection in the flood: ", good, " of 100"));
    check::say(str("  idle ones after it: ", ask(idle, "/known"), ", ", ask(idle_tls, "/known"), ", h2c ", ask_h2(h2, enc, 3)));

    // Places for new ones.
    http::hangup(h2);
    http::hangup(idle.s);
    http::hangup(idle_tls.s);
    sleep_ms(300);
    let at = http::net_clock_ms();
    var late = enter(port, "");
    var late_tls = enter(port, chain);
    check::say(str("  new ones in the flood: in time ", http::net_clock_ms() - at < 15000));
    good = 0;
    for i in 20 {
        if ask(late, "/known") == "200 true" && ask(late_tls, "/known") == "200 true" { good++; }
        sleep_ms(50);
    }
    check::say(str("    and stay: ", good, " of 20"));

    check::say(str("  a client known once: ", ask(late, "/once"), ", and then revoked"));
    ask(busy, "/revoke/known");
    check::say(str("  revoked: ", ask(late, "/once"), "then ", closes(late)));
    check::say(str("  its mark taken off: ", ask(late_tls, "/off/known"), ", then ", closes(late_tls)));
    http::hangup(busy.s);
    check::said(by);
    thread_wait(flood);
}

// Whether the server closes c in the flood.
fn closes(c: Client&) -> const u8[:] {
    var buf: u8[4096] = [0; 4096];
    let until = http::net_clock_ms() + 15000;
    loop {
        let left = until - http::net_clock_ms();
        guard left > 0 else { return "stays"; }
        let n = http::recv(c.s, buf, left);
        if n == 0 || n < 0 && n != -http::EAGAIN && n != -http::EINTR {
            http::hangup(c.s);
            return "closed";
        }
    }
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
    let port = check::ports(9);
    let kinds = check::loops();
    var ids: i64[>..] = [];
    for kind, i: i32 in kinds {
        var cfg = http::Config { address: "127.0.0.1", port: port + 3 * i, workers: 1, max_conns: 12, max_trusted: 4,
                                 head_first: true, request_ms: 30000, body_ms: 30000, linger_ms: 30000, .. };
        if !check::on_windows() {
            cfg.listeners.push(http::Listener { port: port + 3 * i + 1, tls: true, .. });
            cfg.listeners.push(http::Listener { port: port + 3 * i + 2, h2c: true, .. });
        }
        ids.push(thread_spawn(worker, cfg, ctx, kind));
    }
    // Each loop's clients on a thread of their own.
    var names: const u8[:][..3] = [];
    for kind, i: i32 in kinds {
        names.push(["serve_epoll", "serve", "serve, emulated"][kind]);
        ids.push(thread_spawn(run, i as i64, port + 3 * i, copy(chain)));
    }
    check::print_said(names);
    http::stop();
    for id in ids { thread_wait(id); }
}
