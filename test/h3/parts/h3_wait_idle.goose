// How long an HTTP/3 exchange may wait, in simulated time: the test calls the
// loop's side of HTTP/3 (h3_ready, h3_tick) itself, over a real socket. One
// at rest, before its response or with one whose bytes the client has, waits
// past the 30 s a stream gets to move and past the idle timeout, 10 minutes
// here, and PINGs keep the connection; a client that stops answering is
// dropped at the idle timeout, its own when that's shorter, and the exchange
// gets CLOSED once. A client that takes no more of a response for write_ms,
// 10 s, has that stream reset, and the exchanges beside it wait on. A connection whose
// exchange waits no longer has the 30 s again. Past the handshake, one with
// nothing to do leaves the loop asleep.
namespace h3_wait_idle;

import std;
import http from "../../../";
import check from "../../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.quic;
import http.tls;
import http.h3;

root struct Loop {
    srv: http::TlsServer,
    h3:  http::H3Server,
    cfg: http::Config,
    // The simulated clock, in ms.
    now: i64 = 1000,
}

var log: u8[..1024] = [];
var to:  http::MailAddress;
var fresh = false;

// /wait answers its WAKE; /begun has sent a few bytes, and /big 5,000, when
// they wait.
fn handle(ev: http::Event, out: http::Reply) {
    if ev.kind == http::CLOSED {
        format(log, " CLOSED ", ev.status);
        return;
    }
    if ev.kind == http::REQUEST {
        let p = ev.req.target;
        if p != "/wait" {
            http::begin(out, 200, -1);
            var piece: u8[>..] = [];
            piece.resize(if p == "/big" { 5000 } else { 5 }, 'x');
            http::send(out, piece);
        }
        http::later(out, 3600000);
        assert(out.stream.waiting);
        to = out.stream.later;
    } else if ev.kind == http::WAKE {
        if out.stream.open {
            http::send(out, "!");
            http::end(out);
        } else { http::respond(out, 200, "text/plain", "woken"); }
    }
}

fn turn(l: Loop&) {
    var p = http::H3Pair<http::OneContext, bool> { t: l.srv, h: l.h3 };
    h3client::settle();
    http::h3_ready(p, 0, l.cfg, fresh, "", l.now) { ev, st, out => handle(ev, out); };
    http::h3_tick(p, l.cfg, fresh, "", l.now) { ev, st, out => handle(ev, out); };
}

// How long the loop may sleep, up to a second.
fn sleeps(l: Loop&) -> i32 {
    var p = http::H3Pair<http::OneContext, bool> { t: l.srv, h: l.h3 };
    return http::h3_wait(p, l.now, 1000);
}

fn wake(l: Loop&, a: http::MailAddress) {
    var p = http::H3Pair<http::OneContext, bool> { t: l.srv, h: l.h3 };
    http::h3_delivered(p, a.key, 1, "", "", l.now) { ev, st, out => handle(ev, out); };
}

// ms of the simulated clock pass, in steps of 50, or until the server has no
// connection: how many did.
fn pass(l: Loop&, c: h3client::Client&, ms: i64) -> i64 {
    let from = l.now;
    while l.now < from + ms && http::h3open > 0 {
        l.now += 50;
        turn(l);
        h3client::take(c, 0);
        turn(l);
    }
    return l.now - from;
}

fn client(l: Loop&, ctx: tls::Context, hello: h3client::Hello) -> h3client::Client {
    var c = h3client::open(ctx, l.cfg.port, hello);
    for i in 200 {
        guard !c.confirmed else { break; }
        pass_one(l, c);
    }
    assert(c.confirmed);
    return c;
}

fn pass_one(l: Loop&, c: h3client::Client&) {
    l.now += 5;
    turn(l);
    h3client::take(c, 1);
    turn(l);
}

fn ask(l: Loop&, c: h3client::Client&, id: i64, path: const u8[:]) -> http::MailAddress {
    h3client::request(c, id, "GET", path);
    to = http::MailAddress { .. };
    for i in 200 {
        guard to.box.slot < 0 else { break; }
        pass_one(l, c);
    }
    assert(to.box.slot >= 0);
    return to;
}

// The events since the last call.
fn events() -> u8[>..] {
    var out: u8[>..] = [];
    out.append(if log.len > 0 { log[..] } else { " none" });
    log.clear();
    return out;
}

// Ends the server's connections, as a client that leaves does.
fn finish(l: Loop&, c: h3client::Client&) {
    if http::h3open > 0 { h3client::leave(c); }
    pass(l, c, 60000);
    assert(http::h3open == 0);
    log.clear();
    h3client::close(c);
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
        srv: http::tls_server(ctx), h3: http::h3_server(),
        cfg: http::Config { port: port, h3: true, max_conns: 8, mail_slots: 4, max_waiting: 8, .. }, ..
    };
    let box, err = http::open_waiting(l.cfg, 0);
    assert(err.code == 0);
    http::timer_reset(http::wait_timers, 8);
    http::h3max_conns = 8;
    let a, ok = http::address("127.0.0.1");
    http::h3fds.push(http::net_udp_open(a.ip, port, 0));
    assert(ok && http::h3fds[0] >= 0);

    var idle = client(l, ctx, h3client::Hello { .. });
    pass(l, idle, 2000);
    print("an idle connection: the loop sleeps ", sleeps(l), " ms");
    let first = ask(l, idle, 0, "/wait");
    pass(l, idle, 2000);
    print("  and with a waiting exchange ", sleeps(l), " ms, STALE ", !http::mail_live(first));
    finish(l, idle);

    for path in ["/wait", "/begun"] {
        var c = client(l, ctx, h3client::Hello { .. });
        let w = ask(l, c, 0, path);
        pass(l, c, 600000);
        print(path, " after 10 minutes: open ", http::h3open, ", events", events(), ", PINGs answered ", c.pings > 10);
        wake(l, w);
        turn(l);
        h3client::take(c, 1);
        print("  woken: ", h3client::answer(c, 0));
        let quiet = pass(l, c, 100000);
        print("  then nothing: closed after ", quiet / 1000, " s, by the application ", c.closed_app, " with ", c.code);
        finish(l, c);
    }

    for idle in [30000, 10000] {
        var c = client(l, ctx, h3client::Hello { idle_ms: idle, .. });
        let w = ask(l, c, 0, "/wait");
        pass(l, c, 100000);
        assert(http::h3open == 1);
        // Just past a PING.
        let had = c.pings;
        while c.pings == had { pass(l, c, 50); }
        c.mute = true;
        let left = pass(l, c, 100000);
        print("a client gone, whose idle timeout is ", idle / 1000, " s: dropped after ", left / 1000, " s, events", events(),
              ", STALE ", !http::mail_live(w));
        finish(l, c);
    }

    var c = client(l, ctx, h3client::Hello { window: 1000, .. });
    let w = ask(l, c, 0, "/wait");
    let b = ask(l, c, 4, "/big");
    pass(l, c, 9000);
    print("a response stalled for 9 s: ", h3client::answer(c, 4), ", events", events());
    pass(l, c, 4000);
    let g .= h3client::stream(c, 4);
    print("  for 13 s: reset ", g.reset, ", events", events(), ", STALE ", !http::mail_live(b));
    pass(l, c, 100000);
    print("  the one beside it: open ", http::h3open, ", STALE ", !http::mail_live(w));
    wake(l, w);
    turn(l);
    h3client::take(c, 1);
    print("  woken: ", h3client::answer(c, 0));
    let d = ask(l, c, 8, "/big");
    pass(l, c, 35000);
    print("  the only one stalled: reset ", h3client::stream(c, 8).reset, ", events", events(), ", STALE ", !http::mail_live(d));
    finish(l, c);
    http::net_close(http::h3fds[0]);
    http::release(l.srv);
    tls::free(ctx);
}
