// The server's RESET_STREAM, and the STOP_SENDING beside it, sent again when
// their packet is lost, for a malformed request, for one its client reset
// before any of its bytes, and for a response cut short: the stream gives back
// what it held at once and stays until the client has the reset, then closes.
// A client that never acknowledges doesn't hold up a graceful stop, or outlive
// its idle timeout. A STOP_SENDING for a response the client has whole resets
// nothing. In simulated time, as h3_wait_idle.
namespace h3_lost_reset;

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

// /cut begins an answer and cuts it short, and others are answered at once.
fn handle(ev: http::Event, out: http::Reply) {
    if ev.kind != http::REQUEST { return; }
    if ev.req.target == "/cut" {
        http::begin(out, 200, -1);
        http::send(out, "half");
        http::cut(out);
    } else { http::respond(out, 200, "text/plain", "hello"); }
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

fn stands(id: i64) -> const u8[:] {
    let k = http::strm_find(http::h3conns[0], id);
    if k < 0 { return "closed"; }
    return if http::h3strms[k].tx.data.cap > 0 || http::h3strms[k].rx.data.cap > 0 { "open, holding bytes" } else { "open" };
}

// The server's connection is done, and its slot free.
fn gone(l: Loop&, c: h3client::Client&) {
    l.now += 40000;
    rounds(l, c, 3);
    l.now += 40000;
    rounds(l, c, 3);
    assert(http::h3open == 0);
    h3client::close(c);
}

fn client_reset(c: h3client::Client&, id: i64, final: i64) {
    var f: u8[>..] = [];
    http::quic_write_frame2(f, http::QF_RESET_STREAM, id, 0x10c);
    http::qv_put(f, final);
    h3client::send(c, 2, f);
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
        srv: http::tls_server(ctx), h3: http::h3_server(), cfg: http::Config { port: port, h3: true, max_conns: 8, max_head: 8192, mail_slots: 4, max_waiting: 8, .. }, ..
    };
    let box, err = http::open_waiting(l.cfg, 0);
    assert(err.code == 0);
    http::timer_reset(http::wait_timers, 8);
    http::h3max_conns = 8;
    assert(random_bytes(http::h3token_key));
    let a, ok = http::address("127.0.0.1");
    http::h3fds.push(http::net_udp_open(a.ip, port, 0));
    assert(ok && http::h3fds[0] >= 0);

    fn begin(c: h3client::Client&, what: const u8[:]) {
        if starts_with(what, "malformed, and reset") || what == "malformed" { h3client::request(c, 0, "G T", "/", false); }
        else if what == "malformed, and whole" { h3client::request(c, 0, "G T", "/"); }
        else if what == "reset by the client" { client_reset(c, 0, 0); }
        else { h3client::request(c, 0, "GET", "/cut"); }
    }

    for what in ["malformed", "malformed, and whole", "malformed, and reset by the client", "reset by the client", "cut"] {
        var c = client(l, ctx);
        // What comes while it's mute is lost.
        c.mute = true;
        begin(c, what);
        rounds(l, c, 5);
        if what == "malformed, and reset by the client" { client_reset(c, 0, 1000); }
        // Another packet, so that the server has a turn before its probe.
        h3client::send_ping(c);
        rounds(l, c, 2);
        print(what, ": its RESET_STREAM lost, ", stands(0));
        c.mute = false;
        rounds(l, c, 400);
        let g .= h3client::stream(c, 0);
        print("  sent again: ", g.reset, ", STOP_SENDING ", g.stop, ", ", stands(0));
        if what == "malformed" {
            client_reset(c, 0, 1000);
            rounds(l, c, 3);
            print("  its size known: ", stands(0));
        }
        h3client::request(c, 4, "GET", "/");
        rounds(l, c, 5);
        print("  then ", h3client::answer(c, 4), ", ", stands(4));
        h3client::leave(c);
        gone(l, c);
    }

    // The client never has the reset.
    var c = client(l, ctx);
    c.mute = true;
    begin(c, "malformed");
    rounds(l, c, 5);
    print("never acknowledged: ", stands(0), ", connections ", http::h3open);
    gone(l, c);

    // The worker stops: the client has GOAWAY, and neither the reset nor a
    // reason to say how long its request was.
    c = client(l, ctx);
    c.mute = true;
    begin(c, "malformed");
    rounds(l, c, 5);
    c.mute = false;
    var p = http::H3Pair<http::OneContext, bool> { t: l.srv, h: l.h3 };
    http::h3_stop(p, l.now);
    let from = l.now;
    while !c.closed && l.now < from + 5000 { rounds(l, c, 1); }
    print("the worker stops: closed ", c.closed, " with ", c.code, " within 100 ms ", l.now - from <= 100, ", stream ", h3client::stream(c, 0).reset);
    gone(l, c);
    http::h3stopping = false;

    // The answer is acknowledged while the client still uploads.
    c = client(l, ctx);
    h3client::request(c, 0, "POST", "/", false);
    h3client::body(c, 0, 'b', 20000, false);
    rounds(l, c, 5);
    h3client::send(c, 2, "\x05\x00\x41\x0c");
    rounds(l, c, 5);
    print("answered ", h3client::answer(c, 0), ", then STOP_SENDING: ", stands(0), ", reset ", h3client::stream(c, 0).reset);
    client_reset(c, 0, 30000);
    c.mute = true;
    rounds(l, c, 1);
    print("  its size known: ", stands(0));
    c.mute = false;
    h3client::leave(c);
    gone(l, c);
    http::net_close(http::h3fds[0]);
    http::release(l.srv);
    tls::free(ctx);
}
