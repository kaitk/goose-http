// A TLS client that sends KeyUpdates that ask for one back and reads nothing:
// what the server queues for it stays bounded, on serve_epoll, serve's ring and
// the emulated ring. goose-tls's own server ends such a connection, and
// libssl's (GOOSE_TLS_SERVER=openssl) answers each: there the loop has to stop
// reading, and once the client reads, it's served as before: a request sent
// after the flood, one that waits meanwhile, an upgraded connection's bytes, and
// a response whose request body is dropped, over HTTP/1.1, and requests over h2.
// Windows lacks serve_epoll, and IOCP has no TLS.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;

// libssl's, which goose-tls's client connections are.
extern fn key_update(ssl: i64, kind: i32) -> i32 = "SSL_key_update";
extern fn test_small_buffers(fd: i32) -> i32;
let UPDATE_REQUESTED: i32 = 1;

// Each update's answer is a record of 27 bytes: 2.7 MB of them for all.
let UPDATES = 100000;
// More than the sockets' buffers, max_queued and max_drain hold.
let MOST = 1000000;

let EPOLL = 0;
let RING = 1;
let EMULATED = 2;

fn handle(ev: http::Event, out: http::Reply) {
    let r = ev.req.target;
    if ev.kind == http::REQUEST {
        assert(test_small_buffers(out.fd) == 0);
        if r == "/raw" { http::upgrade(out, "bytes"); }
        else if r == "/wait" { http::later(out, 6000); }
        else if r == "/drop" {
            http::drop_input(out);
            http::later(out, 6000);
        } else { http::respond(out, 200, "text/plain", "answered"); }
    } else if ev.kind == http::TIMEOUT { http::respond(out, 200, "text/plain", "waited"); }
    else if ev.kind == http::BODY { http::send(out, ev.data); }
}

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

root struct Client {
    s:    http::Socket,
    conn: tls::Conn,
    // Bytes for the socket, the plaintext read, the count of what came, and
    // whether the server ended the connection.
    out:   u8[>..] = [],
    text:  u8[>..] = [],
    came:  i64     = 0,
    ended: bool    = false,
}

// Moves c's bytes for at most ms, once: what the socket takes, and with
// reading, what it has. Returns whether anything moved.
fn step(c: Client&, reading: bool, ms: i32) -> bool {
    var buf: u8[16384] = [0; 16384];
    loop {
        let n = tls::drain(c.conn, buf);
        guard n > 0 else { break; }
        c.out.append(buf[..n]);
    }
    http::net_poll(c.s.fd, (if reading { http::EPOLLIN } else { 0 }) | (if c.out.len > 0 { http::EPOLLOUT } else { 0 }), ms);
    var moved = false;
    if c.out.len > 0 {
        let n = http::net_send(c.s.fd, c.out);
        if n > 0 {
            c.out[..c.out.len - n].move_from(c.out[n..]);
            c.out.resize(c.out.len - n, 0);
            moved = true;
        } else if n != -http::EAGAIN { c.ended = true; }
    }
    guard reading else { return moved; }
    let n = http::net_recv(c.s.fd, buf);
    if n > 0 {
        c.came += n;
        tls::feed(c.conn, buf[..n]);
        loop {
            var text: u8[16384] = [0; 16384];
            let k = tls::read(c.conn, text);
            guard k > 0 else {
                if k != tls::WANT_INPUT { c.ended = true; }
                break;
            }
            c.text.append(text[..k]);
        }
        moved = true;
    } else if n != -http::EAGAIN { c.ended = true; }
    return moved;
}

fn say(c: Client&, bytes: const u8[:]) { assert(tls::write(c.conn, bytes) == bytes.len); }

// Reads c until its text holds what, or it ended.
fn reads(c: Client&, what: const u8[:]) -> bool {
    let until = http::net_clock_ms() + 10000;
    while find(c.text, what) < 0 && !c.ended && http::net_clock_ms() < until { step(c, true, 100); }
    return find(c.text, what) >= 0;
}

fn h2_ask(out: u8[>..]&, id: i64, path: const u8[:]) {
    var enc = http::hpack_table();
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", "GET");
    http::hpack_encode(enc, fb, ":scheme", "https");
    http::hpack_encode(enc, fb, ":path", path);
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, id, fb, true);
}

fn run(port: i32, chain: const u8[:], what: const u8[:]) {
    let h2 = what == "h2";
    let trusting, ok = tls::client_trusting(chain, [if h2 { "h2" } else { "http/1.1" }]);
    assert(ok);
    let s, e = http::connect("127.0.0.1", port, 5000);
    assert(e.code == 0 && test_small_buffers(s.fd) == 0);
    var c = Client { s: s, conn: tls::connect(trusting, "localhost"), .. };
    tls::free(trusting);
    while tls::handshake(c.conn) == tls::WANT_INPUT { step(c, true, 5000); }

    var first: u8[>..] = [];
    if h2 {
        first.append(http::H2_PREFACE);
        http::h2_write_settings(first, http::H2Settings { .. });
        h2_ask(first, 1, "/");
    } else if what == "/drop" {
        first.append("POST /drop HTTP/1.1\r\nHost: x\r\nContent-Length: 1000000\r\n\r\nbody");
    } else {
        first.append(str("GET ", what, " HTTP/1.1\r\nHost: x\r\n", if what == "/raw" { "Connection: upgrade\r\nUpgrade: bytes\r\n" } else { "" }, "\r\n"));
    }
    say(c, first);
    let waits = what == "/wait" || what == "/drop";
    if waits { step(c, false, 1000); }
    else { assert(reads(c, if what == "/raw" { "\r\n\r\n" } else { "answered" })); }
    c.text.clear();
    c.came = 0;

    // The flood, until all of it went, none of it has for a second, or 3 s.
    var sent = 0;
    let until = http::net_clock_ms() + 3000;
    while sent < UPDATES && !c.ended && http::net_clock_ms() < until {
        for i in 100 {
            guard key_update(c.conn.id, UPDATE_REQUESTED) == 1 && tls::handshake(c.conn) == 0 else { break; }
            sent++;
        }
        guard step(c, false, 1000) || c.ended else { break; }
    }
    // Then all the server had for it. What it goes on to answer as it's read
    // again isn't what it held, so the rest of the flood waits.
    var rest: u8[>..] = [];
    rest.append(c.out);
    c.out.clear();
    loop { guard !c.ended && c.came <= MOST && step(c, true, 1000) else { break; } }
    print("  ", what, ": bounded ", c.came <= MOST);
    c.out.append(rest);

    // The connection goes on, unless the server ended it.
    let answered = if c.ended { false } else if waits { reads(c, "waited") } else { true };
    var again = answered;
    if again && what != "/drop" {
        c.text.clear();
        var next: u8[>..] = [];
        if h2 { h2_ask(next, 3, "/"); }
        else if what == "/raw" { next.append("echoed"); }
        else { next.append("GET / HTTP/1.1\r\nHost: x\r\n\r\n"); }
        say(c, next);
        again = reads(c, if what == "/raw" { "echoed" } else { "answered" });
    }
    print("    served on, or ended: ", again || c.ended);
    tls::free(c.conn);
    http::hangup(c.s);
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
    let port = check::ports(3);
    var ids: i64[>..] = [];
    for kind: i32 in 3 {
        let cfg = http::Config { address: "127.0.0.1", port: port + kind, tls: true, workers: 1, mail_slots: 64, max_waiting: 64,
                                 max_drain: 65536, write_ms: 30000, .. };
        ids.push(thread_spawn(worker, cfg, ctx, kind));
    }
    sleep_ms(300);
    for kind: i32 in 3 {
        print(["serve_epoll", "serve", "serve, emulated"][kind]);
        for what in ["/", "/wait", "/raw", "/drop", "h2"] { run(port + kind, chain, what); }
    }
    http::stop();
    for id in ids { thread_wait(id); }
    tls::free(ctx);
}
