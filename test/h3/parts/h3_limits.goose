// Limits of an HTTP/3 connection that no client reaches in a test's time, each
// one step before it: the packets that a key may seal, and those that don't
// authenticate (RFC 9001, section 6.6), which close it with AEAD_LIMIT_REACHED;
// how often a closed one answers (RFC 9000, section 10.2.1); and the streams
// one sweep resets. In simulated time, as h3_update.
namespace h3_limits;

import std;
import http from "../../../";
import check from "../../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.quic;
import http.tls;
import http.h3;

root struct Loop { srv: http::TlsServer, h3: http::H3Server, cfg: http::Config, now: i64 = 1000 }

var fresh = false;

fn turn(l: Loop&) {
    var p = http::H3Pair<http::OneContext, bool> { t: l.srv, h: l.h3 };
    h3client::settle();
    http::h3_ready(p, 0, l.cfg, fresh, "", l.now) { ev, st, out => handle(ev, out); };
    http::h3_tick(p, l.cfg, fresh, "", l.now) { ev, st, out => handle(ev, out); };
}

fn handle(ev: http::Event, out: http::Reply) {
    guard ev.kind == http::REQUEST else { return; }
    var body: u8[>..] = [];
    body.resize(if ev.req.target == "/long" { 1000 } else { 5 }, 'b');
    http::respond(out, 200, "text/plain", body);
}

fn rounds(l: Loop&, c: h3client::Client&, n: i64) {
    for i in n {
        l.now += 5;
        turn(l);
        h3client::take(c, 1);
    }
}

fn client(l: Loop&, ctx: tls::Context, hello: h3client::Hello = h3client::Hello { .. }) -> h3client::Client {
    var c = h3client::open(ctx, l.cfg.port, hello);
    for i in 40 {
        guard !c.confirmed else { break; }
        rounds(l, c, 1);
    }
    assert(c.confirmed);
    return c;
}

// The server's one open connection.
fn live() -> i64 {
    for ci in http::h3conns.len { if http::h3conns[ci].live && http::h3conns[ci].state == http::H3_OPEN { return ci; } }
    assert(false);
    return -1;
}

fn describe(c: const h3client::Client&) -> u8[>..] { str("closed ", c.closed, ", code ", c.code) }

fn get(l: Loop&, c: h3client::Client&, id: i64) -> u8[>..] {
    h3client::request(c, id, "GET", "/");
    rounds(l, c, 10);
    return h3client::answer(c, id);
}

thread_fn run() {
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
    let port = check::ports(1);
    var l = Loop {
        srv: http::tls_server(ctx), h3: http::h3_server(), cfg: http::Config { port: port, h3: true, max_conns: 8, write_ms: 3000, .. }, ..
    };
    http::h3max_conns = 8;
    assert(random_bytes(http::h3token_key));
    let a, ok = http::address("127.0.0.1");
    http::h3fds.push(http::net_udp_open(a.ip, port, 0));
    assert(ok && http::h3fds[0] >= 0);

    var c = client(l, ctx);
    var ci = live();
    http::h3conns[ci].forged = http::H3_FORGERIES - 2;
    for k in 2 {
        var broken = h3client::sealed(c, 2, "\x01");
        broken[broken.len - 1] = broken[broken.len - 1] ^ 1;
        h3client::put(c, broken);
        rounds(l, c, 5);
        print("a forged packet, ", 1 - k, " before the limit: ", describe(c));
    }

    // Closed, it answers the packets 1, 2, 4, 8 and 16 of those that still come.
    var answers = 0;
    for k in 20 {
        h3client::send_ping(c);
        l.now++;
        turn(l);
        c.closed = false;
        h3client::take(c, 1);
        if c.closed { answers++; }
    }
    print("closed, 20 packets more: ", answers, " answers");
    h3client::close(c);

    // Long enough for the closed one to go.
    l.now += 60000;
    turn(l);
    c = client(l, ctx);
    ci = live();
    print("before the last packet its key may seal: ", get(l, c, 0).len > 0, ", ", describe(c));
    http::h3conns[ci].sealed = http::H3_AEAD_PACKETS - 1;
    h3client::request(c, 4, "GET", "/");
    rounds(l, c, 5);
    print("after it: ", describe(c));
    h3client::close(c);

    l.now += 60000;
    turn(l);
    // Twelve responses, each held by its stream's window of 100 bytes.
    var held = client(l, ctx, h3client::Hello { window: 100, .. });
    held.skim = true;
    for i in 12 { h3client::request(held, 4 * i, "GET", "/long"); }
    rounds(l, held, 20);
    var before = 0;
    for s in 8 {
        l.now += http::H3_SWEEP_MS;
        turn(l);
        h3client::take(held, 1);
        var n = 0;
        for i in 12 { if h3client::stream(held, 4 * i).reset >= 0 { n++; } }
        if n > before { print("a sweep resets ", n - before, " of the 12 held"); }
        before = n;
    }
    h3client::close(held);
    http::net_close(http::h3fds[0]);
    http::release(l.srv);
    tls::free(ctx);
}
