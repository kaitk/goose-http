// Requests this side stops, answered before their bodies are read: the bytes
// that came for one, read or not, go back to the connection's credit, so that
// a client may go on sending such requests for as long as it likes. So do
// those that come once the client has its whole answer, or never come: the
// stream stays until the client says how long it was, and holds nothing
// else. A RESET_STREAM before anything else of its stream counts the same.
// In simulated time, as h3_wait_idle.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@05807d55ed493c47ff70e686040b8aac9680e09f";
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

var to: http::MailAddress;

// /later waits a second and then answers, and others answer at once, though
// the request goes on.
fn handle(ev: http::Event, out: http::Reply) {
    if ev.kind == http::REQUEST && ev.req.target == "/later" {
        http::later(out, 1000);
        to = out.stream.later;
    }
    if ev.kind == http::WAKE || ev.kind == http::TIMEOUT {
        http::respond(out, 200, "text/plain", if ev.kind == http::WAKE { "woken" } else { "timeout" });
        return;
    }
    if out.stream.waiting { return; }
    if ev.kind != http::REQUEST { return; }
    if ev.req.target == "/big" {
        var body: u8[>..] = [];
        body.resize(300000, 'x');
        http::respond(out, 200, "text/plain", body);
    } else { http::respond(out, 200, "text/plain", if ev.whole { "whole" } else { "early" }); }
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

fn stream(l: Loop&, c: h3client::Client&, id: i64, off: i64, bytes: const u8[:]) {
    var f: u8[>..] = [];
    http::quic_write_stream_head(f, id, off, bytes.len, false);
    f.append(bytes);
    h3client::send(c, 2, f);
    rounds(l, c, 3);
}

fn reset(l: Loop&, c: h3client::Client&, id: i64, final: i64) {
    var f: u8[>..] = [];
    http::quic_write_frame2(f, http::QF_RESET_STREAM, id, 0x10c);
    http::qv_put(f, final);
    h3client::send(c, 2, f);
    rounds(l, c, 3);
}

// How the server has stream id, and the connection's bytes.
fn stands(what: const u8[:], id: i64) {
    let c .= http::h3conns[0];
    let k = http::strm_find(c, id);
    print("  ", what, ": ", if k < 0 { "closed" } else { "open" }, if k >= 0 && http::h3strms[k].tx.data.cap > 0 { ", holding bytes" } else { "" },
          ", ", c.rx_total, " bytes of the client's, not given back ", c.rx_total - c.rx_read, ", queued ", c.queued);
}

fn finish(l: Loop&, c: h3client::Client&) {
    if !c.closed { h3client::leave(c); }
    rounds(l, c, 5);
    l.now += 10000;
    rounds(l, c, 3);
    assert(http::h3open == 0);
    h3client::close(c);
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

    // Whole uploads, each more than is gathered before REQUEST, and few enough
    // datagrams that the server has the end before it answers.
    var c = client(l, ctx);
    var early = 0;
    var charged = 0;
    var held = 0;
    for i in 100 {
        let id = i * 4;
        h3client::request(c, id, "POST", "/early", false);
        h3client::body(c, id, 'b', 28000, true);
        rounds(l, c, 4);
        if h3client::answer(c, id) == "200 early" { early++; }
        let k .= http::h3conns[0];
        charged = k.rx_total;
        held = max(held, k.rx_total - k.rx_read);
    }
    print("uploads of 28,000 bytes answered before they were read: ", early, " of 100, the client's bytes ",
          charged > 100 * 28000, ", not given back ", held);
    finish(l, c);

    // An answer that comes after a wait, while the client still uploads.
    for wake in [true, false] {
        c = client(l, ctx);
        h3client::request(c, 0, "POST", "/later", false);
        h3client::body(c, 0, 'b', 20000, false);
        rounds(l, c, 4);
        var p = http::H3Pair<http::OneContext, bool> { t: l.srv, h: l.h3 };
        if wake { http::h3_delivered(p, to.key, 1, "", "", l.now) { ev, st, out => handle(ev, out); }; }
        else { http::h3_timed_out(p, to.key, "", l.now) { ev, st, out => handle(ev, out); }; }
        rounds(l, c, 4);
        let k .= http::h3conns[0];
        print("answered after a wait, ", h3client::answer(c, 0), ": told to stop ", h3client::stream(c, 0).stop == 0x100,
              ", not given back ", k.rx_total - k.rx_read);
        finish(l, c);
    }

    // The client has its answer before the rest of its upload comes.
    for end in [true, false] {
        c = client(l, ctx);
        h3client::request(c, 0, "POST", "/early", false);
        h3client::body(c, 0, 'b', 20000, false);
        rounds(l, c, 6);
        print("answered ", h3client::answer(c, 0), ", then ", if end { "the client's end" } else { "its RESET_STREAM" });
        stands("before", 0);
        stream(l, c, 0, 21000, "past a gap");
        stands("late bytes", 0);
        if end { h3client::send(c, 2, "\x0f\x00\x80\x00\x60\x00\x01x"); } else { reset(l, c, 0, 500000); }
        rounds(l, c, 3);
        stands("its final size", 0);
        stream(l, c, 0, 22000, "again");
        reset(l, c, 0, if end { 24577 } else { 500000 });
        stands("the same again", 0);
        finish(l, c);
    }

    // A response the client stops, of a request it never ends.
    c = client(l, ctx);
    h3client::request(c, 0, "POST", "/big", false);
    h3client::body(c, 0, 'b', 20000, false);
    c.mute = true;
    rounds(l, c, 2);
    stands("a large answer under way", 0);
    var f: u8[>..] = [];
    http::quic_write_frame2(f, http::QF_STOP_SENDING, 0, 0x10c);
    c.mute = false;
    h3client::send(c, 2, f);
    // Its window is full until a probe has the client acknowledge again.
    rounds(l, c, 300);
    stands("stopped by the client", 0);
    finish(l, c);

    c = client(l, ctx);
    print("RESET_STREAM before anything else");
    reset(l, c, 4, 300000);
    stands("its stream", 4);
    stands("the one below", 0);
    stream(l, c, 4, 0, "late");
    stands("with late bytes", 4);
    print("  its answer:", h3client::answer(c, 4));
    h3client::request(c, 0, "GET", "/");
    rounds(l, c, 4);
    print("  the one below: ", h3client::answer(c, 0));
    finish(l, c);
    http::net_close(http::h3fds[0]);
    http::release(l.srv);
    tls::free(ctx);
}
