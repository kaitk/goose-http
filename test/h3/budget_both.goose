// A worker's share between HTTP/3 and TCP (Config.memory_budget), on both
// loops, which end the TCP connections HTTP/3's growth takes the place of. A
// TCP client that reads nothing is reset once HTTP/3's clients need the room,
// and an HTTP/3 client that acknowledges nothing is ended once TCP's do. A TCP
// connection the handler marked (Config.max_trusted) outlasts HTTP/3's.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;
import http.h3;

let MIB: i64 = 1048576;

fn handle(ev: http::Event, out: http::Reply) {
    guard ev.kind == http::REQUEST else { return; }
    let req = ev.req;
    if req.target == "/huge/known" { assert(out.trust()); }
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

// A TCP connection that asks for 8 MiB and reads none of it, charged by the
// time this returns.
fn blocked(port: i32, path: const u8[:] = "/huge") -> http::Socket {
    for i in 500 {
        let s, e = http::connect("127.0.0.1", port, 1000);
        if e.code == 0 {
            assert(http::send_all(s, str("GET ", path, " HTTP/1.1\r\nHost: x\r\n\r\n"), 1000).code == 0);
            sleep_ms(300);
            return s;
        }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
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

fn run(name: const u8[:], ctx: tls::Context, port: i32) {
    // Three of TCP's take 9 MiB of the 13, and two of HTTP/3's the rest and
    // more.
    var a = blocked(port + 1);
    var b = blocked(port + 1);
    var c = blocked(port + 1);
    sleep_ms(2000);
    var d = stalled(ctx, port);
    var e = stalled(ctx, port);
    sleep_ms(300);
    print(name, ": HTTP/3 needs room: TCP's first ", end(a), ", second ", end(b), ", third ", end(c), "; HTTP/3's ended ", ended(d), " ",
          ended(e));
    http::hangup(a);
    http::hangup(b);
    http::hangup(c);
    h3client::leave(d);
    h3client::leave(e);
    h3client::close(d);
    h3client::close(e);
    sleep_ms(500);
    var cs: h3client::Client[>..] = [];
    for i in 7 { cs.push(stalled(ctx, port)); }
    sleep_ms(2500);
    var f = blocked(port + 1);
    print(name, ": TCP does: HTTP/3's first ended ", ended(cs[0]), ", last ", ended(cs[6]), "; TCP's ", end(f));
    http::hangup(f);
    for &x in cs {
        if !x.closed { h3client::leave(x); }
        h3client::close(x);
    }
    sleep_ms(500);
    var known: http::Socket[>..] = [];
    for i in 3 { known.push(blocked(port + 1, "/huge/known")); }
    sleep_ms(2000);
    var g = stalled(ctx, port);
    var h = stalled(ctx, port);
    sleep_ms(300);
    print(name, ": and three marked: ", end(known[0]), ", ", end(known[1]), ", ", end(known[2]), "; HTTP/3's ended ", ended(g) || ended(h));
    for &s in known { http::hangup(s); }
    h3client::leave(g);
    h3client::leave(h);
    h3client::close(g);
    h3client::close(h);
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
    http::budget_share_set(13 * MIB);
    defer http::budget_share_set(http::BUDGET_UNSET);
    let port = check::ports(4);
    var threads: i64[>..] = [];
    for i in 2 {
        var cfg = http::Config { address: "127.0.0.1", port: port + 2 * i as i32, tls: true, h3: true, workers: 1, max_trusted: 4, .. };
        cfg.listeners.push(http::Listener { port: port + 2 * i as i32 + 1 });
        threads.push(thread_spawn(worker, cfg, ctx, i == 1));
    }
    run("serve", ctx, port);
    run("serve_epoll", ctx, port + 2);
    http::stop();
    for t in threads { thread_wait(t); }
    tls::free(ctx);
}
