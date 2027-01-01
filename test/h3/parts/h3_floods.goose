// A client's budget for requests reset before their answer, as h2's: 512 at
// once and 32 a second, past which the connection closes with
// H3_EXCESSIVE_LOAD (263). It counts a request the client resets, before the
// server has read it or while it waits, or stops the answer of, and one its
// errors made the server reset, each once. It doesn't count one answered, and
// a client that resets all 128 it may have open, and again, or 25 a second for
// minutes, or sends many small control frames, stays.
// In simulated time, as h3_wait_idle.
namespace h3_floods;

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

var calls = 0;

// /later waits, and others answer at once.
fn handle(ev: http::Event, out: http::Reply) {
    if ev.kind != http::REQUEST { return; }
    calls++;
    if ev.req.target == "/later" { http::later(out, 60000); }
    else { http::respond(out, 200, "text/plain", "hello"); }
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

fn finish(l: Loop&, c: h3client::Client&) {
    if !c.closed { h3client::leave(c); }
    rounds(l, c, 5);
    l.now += 10000;
    rounds(l, c, 3);
    assert(http::h3open == 0);
    h3client::close(c);
}

fn head(f: u8[>..]&, id: i64, path: const u8[:], method: const u8[:] = "GET") -> i64 {
    var fb: u8[>..] = [];
    http::qpack_begin(fb);
    http::qpack_encode(fb, ":method", method);
    http::qpack_encode(fb, ":scheme", "https");
    http::qpack_encode(fb, ":path", path);
    http::qpack_encode(fb, ":authority", "localhost");
    var w: u8[>..] = [];
    h3client::frame(w, 1, fb);
    http::quic_write_stream_head(f, id, 0, w.len, true);
    f.append(w);
    return w.len;
}

fn reset(f: u8[>..]&, id: i64, final: i64) {
    http::quic_write_frame2(f, http::QF_RESET_STREAM, id, 0x10c);
    http::qv_put(f, final);
    http::quic_write_frame2(f, http::QF_STOP_SENDING, id, 0x10c);
}

// Up to n requests, 32 at a time, ms apart, until the connection closes: F
// writes a packet for each, and a later one, which may be empty.
fn flood<F>(l: Loop&, ctx: tls::Context, what: const u8[:], n: i64, ms: i64) {
    var c = client(l, ctx);
    calls = 0;
    var id = 0;
    while id < 4 * n && !c.closed {
        for i in 32 {
            var f: u8[>..] = [];
            F(&f, id + 4 * i, false);
            h3client::send(c, 2, f);
        }
        rounds(l, c, 2);
        for i in 32 {
            guard !c.closed else { break; }
            var f: u8[>..] = [];
            F(&f, id + 4 * i, true);
            if f.len > 0 { h3client::send(c, 2, f); }
        }
        id += 128;
        rounds(l, c, 2);
        l.now += max(ms - 20, 0);
        // What came of them isn't kept.
        c.streams.clear();
        c.sent.clear();
    }
    if c.closed { print(what, ": closed ", c.code, " within ", id / 4, ", calls ", calls); }
    else { print(what, ": open after ", n, ", calls ", calls); }
    finish(l, c);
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
        srv: http::tls_server(ctx), h3: http::h3_server(), cfg: http::Config { port: port, h3: true, max_conns: 8, max_head: 8192, mail_slots: 4, max_waiting: 64, .. }, ..
    };
    let box, err = http::open_waiting(l.cfg, 0);
    assert(err.code == 0);
    http::timer_reset(http::wait_timers, 64);
    http::h3max_conns = 8;
    assert(random_bytes(http::h3token_key));
    let a, ok = http::address("127.0.0.1");
    http::h3fds.push(http::net_udp_open(a.ip, port, 0));
    assert(ok && http::h3fds[0] >= 0);

    fn stop(f: u8[>..]&, id: i64) { http::quic_write_frame2(f, http::QF_STOP_SENDING, id, 0x10c); }
    flood(l, ctx, "requests each with its reset", 2000, 0) { f, id, late =>
        if !late { reset(f, id, head(f, id, "/later")); }
    };
    flood(l, ctx, "resets alone", 2000, 0) { f, id, late => if !late { reset(f, id, 0); } };
    flood(l, ctx, "requests that wait, then reset", 2000, 0) { f, id, late =>
        if late { stop(f, id); } else { head(f, id, "/later"); }
    };
    flood(l, ctx, "malformed requests", 2000, 0) { f, id, late => if !late { head(f, id, "/", "G T"); } };
    flood(l, ctx, "requests answered, then stopped", 2000, 0) { f, id, late =>
        if late { stop(f, id); } else { head(f, id, "/"); }
    };
    flood(l, ctx, "256 at once, reset", 256, 0) { f, id, late =>
        if late { stop(f, id); } else { head(f, id, "/later"); }
    };
    flood(l, ctx, "25 a second for 80 s, reset", 2000, 1280) { f, id, late =>
        if late { stop(f, id); } else { head(f, id, "/later"); }
    };
    flood(l, ctx, "requests among PING, MAX_DATA, and PATH_CHALLENGE", 2000, 0) { f, id, late =>
        if !late { head(f, id, "/"); }
        f.push(http::QF_PING);
        http::quic_write_frame1(f, http::QF_MAX_DATA, 1 << 20);
        f.append("\x1a12345678");
    };
    http::net_close(http::h3fds[0]);
    http::release(l.srv);
    tls::free(ctx);
}
