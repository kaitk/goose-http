// A worker's share between HTTP/3 and TCP (Config.memory_budget), on both
// loops, which end the TCP connections HTTP/3's growth takes the place of. A
// TCP client that reads nothing is reset once HTTP/3's clients need the room,
// and an HTTP/3 client that acknowledges nothing is ended once TCP's do. A TCP
// connection the handler marked (Config.max_trusted) outlasts HTTP/3's. What an
// h2 connection's streams hold for its window finds room before it's stored,
// not after the turn: the next request in the same read never sees more than
// the share. HTTP/3's stalled clients go for it, but where they move and h2 has
// more than half the share, the h2 connection being answered does.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;
import http.h3;
import http.hpack;
import http.h2frame;

let MIB:   i64 = 1048576;
let SHARE: i64 = 13 * MIB;
let NAMES = ["serve", "serve_epoll"];

// The most that "/held" saw charged to TCP, and with HTTP/3's bytes.
var most_tcp: i64 = 0;
var most:     i64 = 0;

fn handle(ev: http::Event, out: http::Reply) {
    guard ev.kind == http::REQUEST else { return; }
    let req = ev.req;
    if req.target == "/huge/known" { assert(out.trust()); }
    if req.target == "/most" {
        http::respond(out, 200, "text/plain", str(most_tcp, " ", most, " ."));
        most_tcp = 0;
        most = 0;
        return;
    }
    if req.target == "/held" {
        most_tcp = max(most_tcp, http::blocked_held);
        most = max(most, http::blocked_held + http::h3long_live);
    }
    var b: u8[>..] = [];
    b.resize(if starts_with(req.target, "/huge") { 8 * MIB } else { MIB }, 'b');
    http::respond(out, 200, "text/plain", b);
}

thread_fn worker(cfg: http::Config, ctx: tls::Context, epoll: bool) {
    var t = http::tls_server(ctx);
    var fresh = false;
    var q = http::h3_server(fresh);
    let e = if epoll { http::serve_epoll(cfg, fresh, t, q) { ev, st, out => handle(ev, out); } }
            else { http::serve(cfg, fresh, t, q) { ev, st, out => handle(ev, out); } };
    if e.code != 0 { http::report(e); }
    http::release(t);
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

// A TCP connection that asks for 8 MiB and reads none of it, charged by the
// time this returns.
fn blocked(port: i32, path: const u8[:] = "/huge") -> http::Socket {
    var s = dial(port);
    assert(http::send_all(s, str("GET ", path, " HTTP/1.1\r\nHost: x\r\n\r\n"), 1000).code == 0);
    sleep_ms(200);
    return s;
}

// An h2 connection with no window that asks for n responses of 1 MiB in one
// send.
fn held(port: i32, n: i64) -> http::Socket {
    var enc = http::hpack_table();
    defer http::hpack_free(enc);
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { initial_window_size: 0, .. });
    for i in n {
        var fb: u8[>..] = [];
        http::hpack_encode(enc, fb, ":method", "GET");
        http::hpack_encode(enc, fb, ":scheme", "http");
        http::hpack_encode(enc, fb, ":path", "/held");
        http::hpack_encode(enc, fb, ":authority", "localhost");
        http::h2_write_headers(out, 2 * i + 1, fb, true);
    }
    var s = dial(port);
    assert(http::send_all(s, out, 1000).code == 0);
    return s;
}

// Whether the server has ended s, an h2 connection.
fn gone(s: http::Socket) -> bool {
    var buf: u8[4096] = [0; 4096];
    loop {
        let n = http::recv(s, buf);
        if n == -http::EAGAIN { return false; }
        guard n > 0 || n == -http::EINTR else { return true; }
    }
}

// What "/held" saw, in MiB: the most charged to TCP, and whether that and
// HTTP/3's bytes were ever past the share.
fn seen(port: i32) -> i64, bool {
    var s = dial(port);
    assert(http::send_all(s, "GET /most HTTP/1.1\r\nHost: x\r\n\r\n", 1000).code == 0);
    var buf: u8[4096] = [0; 4096];
    let n = http::recv(s, buf, 5000);
    http::hangup(s);
    assert(n > 0);
    let w = words(buf[find(buf, "\r\n\r\n") + 4..n]);
    let tcp, ok = parse_int(w[0]);
    let all, fine = parse_int(w[1]);
    assert(ok && fine);
    return tcp / MIB, all > SHARE;
}

fn stalled(ctx: tls::Context, port: i32) -> h3client::Client {
    var c = h3client::connected(ctx, port, h3client::Hello { window: 1 << 24, .. });
    c.skim = true;
    c.silent = true;
    h3client::request(c, 0, "GET", "/");
    h3client::until(c, 1000) { h3client::stream(it, 0).len > 0 };
    return c;
}

// How s's response ends, read from here on.
fn end(s: http::Socket) -> const u8[:] {
    var buf: u8[65536] = [0; 65536];
    var got: i64       = 0;
    for i in 1 << 20 {
        let n = http::recv(s, buf, 5000);
        if n == -http::ECONNRESET { return "reset"; }
        guard n > 0 else { return "closed"; }
        got += n;
        if got > 8 * MIB { return "whole"; }
    }
    return "too slow";
}

fn ended(c: h3client::Client&) -> bool {
    h3client::take(c, 0);
    return c.closed && c.code == http::H3_EXCESSIVE_LOAD;
}

fn leave(cs: h3client::Client[>..]&) {
    for &c in cs {
        if !c.closed { h3client::leave(c); }
        h3client::close(c);
    }
    cs.clear();
}

// Step by, on both loops at once: loop k's TCP listener is port + 2k + 1, and
// its clients are those of k * n on.
fn step(by: i64, ctx: tls::Context, port: i32) {
    var tcp:  http::Socket[>..]     = [];
    var quic: h3client::Client[>..] = [];
    if by == 0 {
        // Three of TCP's take 9 MiB of the 13, and two of HTTP/3's the rest and
        // more.
        for k: i32 in 2 { for i in 3 { tcp.push(blocked(port + 2 * k + 1)); } }
        sleep_ms(2000);
        for k: i32 in 2 { for i in 2 { quic.push(stalled(ctx, port + 2 * k)); } }
        sleep_ms(300);
        for k in 2 {
            let a = end(tcp[3 * k]);
            let b = end(tcp[3 * k + 1]);
            let c = end(tcp[3 * k + 2]);
            check::say(str(NAMES[k], ": HTTP/3 needs room: TCP's first ", a, ", second ", b, ", third ", c, "; HTTP/3's ended ", ended(quic[2 * k]), " ",
                  ended(quic[2 * k + 1])));
        }
    } else if by == 1 {
        for k: i32 in 2 { for i in 7 { quic.push(stalled(ctx, port + 2 * k)); } }
        sleep_ms(2500);
        for k: i32 in 2 { tcp.push(blocked(port + 2 * k + 1)); }
        for k in 2 {
            let first = ended(quic[7 * k]);
            let last = ended(quic[7 * k + 6]);
            check::say(str(NAMES[k], ": TCP does: HTTP/3's first ended ", first, ", last ", last, "; TCP's ", end(tcp[k])));
        }
    } else if by == 2 {
        for k: i32 in 2 { for i in 3 { tcp.push(blocked(port + 2 * k + 1, "/huge/known")); } }
        sleep_ms(2000);
        for k: i32 in 2 { for i in 2 { quic.push(stalled(ctx, port + 2 * k)); } }
        sleep_ms(300);
        for k in 2 {
            let a = end(tcp[3 * k]);
            let b = end(tcp[3 * k + 1]);
            let c = end(tcp[3 * k + 2]);
            check::say(str(NAMES[k], ": and three marked: ", a, ", ", b, ", ", c, "; HTTP/3's ended ", ended(quic[2 * k]) || ended(quic[2 * k + 1])));
        }
    } else if by == 3 {
        for k: i32 in 2 { for i in 7 { quic.push(stalled(ctx, port + 2 * k)); } }
        sleep_ms(2500);
        for k: i32 in 2 { tcp.push(held(port + 2 * k + 1, 6)); }
        sleep_ms(300);
        for k in 2 {
            let held_most, past = seen(port + 2 * k as i32 + 1);
            check::say(str(NAMES[k], ": h2 stores 6 MiB: HTTP/3's first ended ", ended(quic[7 * k]), ", last ", ended(quic[7 * k + 6]), "; h2's ", gone(tcp[k]),
                  "; at its last request ", held_most, " MiB charged, ever past the share ", past));
        }
    } else if by == 4 {
        for k: i32 in 2 { for i in 3 { quic.push(stalled(ctx, port + 2 * k)); } }
        for k: i32 in 2 { tcp.push(held(port + 2 * k + 1, 12)); }
        sleep_ms(300);
        for k in 2 {
            let held_most, past = seen(port + 2 * k as i32 + 1);
            check::say(str(NAMES[k], ": and 12 MiB, beside HTTP/3's that move: HTTP/3's ended ", ended(quic[3 * k]) || ended(quic[3 * k + 1]) || ended(quic[3 * k + 2]),
                  "; h2's ", gone(tcp[k]), ", ever past the share ", past));
        }
    }
    for &s in tcp { http::hangup(s); }
    leave(quic);
    check::said(by);
}

// Steps from to last, one after the other.
thread_fn steps(from: i64, last: i64, ctx: tls::Context, port: i32) {
    for by in from..last + 1 {
        step(by, ctx, port);
        // For the loops to see the clients leave.
        if by < last { sleep_ms(500); }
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
    let ctx, made = tls::server(chain, key, ["h3"]);
    assert(made);
    http::budget_share_set(SHARE);
    defer http::budget_share_set(http::BUDGET_UNSET);
    // Two groups of steps at once, each on workers of its own. All five would
    // take more of the sockets' buffers than macOS has.
    let port = check::ports(8);
    var threads: i64[>..] = [];
    for i in 4 {
        var cfg = http::Config { address: "127.0.0.1", port: port + 2 * i as i32, tls: true, h3: true, workers: 1, max_trusted: 4, .. };
        cfg.listeners.push(http::Listener { port: port + 2 * i as i32 + 1 });
        threads.push(thread_spawn(worker, cfg, ctx, i % 2 == 1));
    }
    threads.push(thread_spawn(steps, 0, 1, ctx, port));
    threads.push(thread_spawn(steps, 2, 4, ctx, port + 4));
    check::print_said(["TCP's three, and then HTTP/3's two", "HTTP/3's seven, and then TCP's", "TCP's three, marked", "HTTP/3's seven, and then h2's 6 MiB",
                       "HTTP/3's three that move, and h2's 12 MiB"]);
    http::stop();
    for t in threads { thread_wait(t); }
    tls::free(ctx);
}
