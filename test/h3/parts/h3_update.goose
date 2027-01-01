// Key updates (RFC 9001, section 6): the server follows a client into the
// next key phase, again once it has acknowledged a packet of that one, and
// takes a packet of the previous phase that comes late, for three PTOs. A
// client that updates again before that acknowledgment is closed with
// KEY_UPDATE_ERROR, and a packet that doesn't authenticate changes nothing.
// In simulated time, as h3_wait_idle.
namespace h3_update;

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
    if ev.kind == http::REQUEST { http::respond(out, 200, "text/plain", "hello"); }
}

fn rounds(l: Loop&, c: h3client::Client&, n: i64) {
    for i in n {
        l.now += 5;
        turn(l);
        h3client::take(c, 1);
    }
}

fn client(l: Loop&, ctx: tls::Context) -> h3client::Client {
    var c = h3client::open(ctx, l.cfg.port, h3client::Hello { .. });
    for i in 40 {
        guard !c.confirmed else { break; }
        rounds(l, c, 1);
    }
    assert(c.confirmed);
    return c;
}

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
        srv: http::tls_server(ctx), h3: http::h3_server(), cfg: http::Config { port: port, h3: true, max_conns: 8, .. }, ..
    };
    http::h3max_conns = 8;
    assert(random_bytes(http::h3token_key));
    let a, ok = http::address("127.0.0.1");
    http::h3fds.push(http::net_udp_open(a.ip, port, 0));
    assert(ok && http::h3fds[0] >= 0);

    var c = client(l, ctx);
    print("phase ", http::h3conns[0].phase, ": ", get(l, c, 0));
    var late = h3client::sealed(c, 2, "\x01");
    let late_pn = c.next_pn[2] - 1;
    var lost = h3client::sealed(c, 2, "\x01");
    let lost_pn = c.next_pn[2] - 1;
    h3client::update(c);
    print("an update: ", get(l, c, 4), ", phase ", http::h3conns[0].phase);
    h3client::put(c, late);
    rounds(l, c, 10);
    print("  a late packet of the phase before: acknowledged ", c.acked[late_pn]);
    h3client::update(c);
    print("a second: ", get(l, c, 8), ", phase ", http::h3conns[0].phase);
    h3client::update(c);
    print("a third: ", get(l, c, 12), ", phase ", http::h3conns[0].phase);
    l.now += 5000;
    rounds(l, c, 1);
    h3client::put(c, lost);
    rounds(l, c, 10);
    print("  a packet of the first, later than three PTOs: acknowledged ", c.acked[lost_pn], ", ", get(l, c, 16));

    // One of the next phase, broken on the way.
    h3client::update(c);
    var broken = h3client::sealed(c, 2, "\x01");
    broken[broken.len - 1] = broken[broken.len - 1] ^ 1;
    h3client::put(c, broken);
    rounds(l, c, 5);
    print("a fourth, whose first packet is broken: phase ", http::h3conns[0].phase, ", then ", get(l, c, 20), ", phase ",
          http::h3conns[0].phase);

    h3client::update(c);
    h3client::send_ping(c);
    h3client::update(c);
    h3client::send_ping(c);
    rounds(l, c, 5);
    print("two at once: closed ", c.closed, ", by the application ", c.closed_app, ", code ", c.code);
    h3client::close(c);
    http::net_close(http::h3fds[0]);
    http::release(l.srv);
    tls::free(ctx);
}
