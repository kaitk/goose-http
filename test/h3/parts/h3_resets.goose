// A client's RESET_STREAM says how long its stream was, whatever arrived of
// it: with a final size far past the bytes the server holds, on each kind of
// stream and at each point, nothing more of it is read. The connection goes
// on, or closes with H3_CLOSED_CRITICAL_STREAM (260) where the stream was the
// client's control stream or one of QPACK's. Bytes that come for a stream
// already stopped, by the client or the server, are dropped, and count.
// In simulated time, as h3_wait_idle.
namespace h3_resets;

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

var events: u8[..256] = [];

// /early answers at once, and stops the rest of the request; others wait for
// its end.
fn handle(ev: http::Event, out: http::Reply) {
    format(events, " ", if ev.kind == http::REQUEST { "REQUEST" } else if ev.kind == http::CLOSED { "CLOSED" } else { "piece" });
    if ev.kind == http::REQUEST && (ev.whole || ev.req.target == "/early") { http::respond(out, 200, "text/plain", "hello"); }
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

// How the connection stands: its close, or another request's answer.
fn after(l: Loop&, c: h3client::Client&, id: i64) -> u8[>..] {
    var out: u8[>..] = [];
    if c.closed { format(out, "closed ", c.code, ", by the application ", c.closed_app); }
    else { format(out, "then ", get(l, c, id)); }
    return out;
}

fn finish(l: Loop&, c: h3client::Client&) {
    if !c.closed { h3client::leave(c); }
    rounds(l, c, 5);
    l.now += 10000;
    rounds(l, c, 3);
    assert(http::h3open == 0);
    h3client::close(c);
}

struct Case { name: u8[], id: i64, first: u8[] }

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

    let cases = [
        Case { name: "an unknown stream", id: 14, first: "\x21" },
        Case { name: "one whose type hasn't come whole", id: 14, first: "\x40" },
        Case { name: "one of which nothing came", id: 10, first: "" },
        Case { name: "the control stream", id: 2, first: "" },
        Case { name: "QPACK's encoder stream", id: 14, first: "\x02" },
        Case { name: "QPACK's decoder stream", id: 14, first: "\x03" },
        Case { name: "a request before its HEADERS", id: 0, first: "\x01" },
    ];
    for t in cases {
        for final in [65536, 1 << 20] {
            var c = client(l, ctx);
            // Stream 14 opens those below it.
            if t.id == 10 { stream(l, c, 14, 0, "\x21"); }
            if t.first.len > 0 { stream(l, c, t.id, 0, t.first); }
            assert(final > http::h3short.len + http::h3long.len || final == 65536);
            reset(l, c, t.id, final);
            print(t.name, ", reset at ", final, ": ", after(l, c, 4));
            if !c.closed {
                // The same again, and bytes from before it that come late.
                reset(l, c, t.id, final);
                stream(l, c, t.id, 40000, "late");
                print("  again, and with late bytes: ", after(l, c, 8));
                if t.id == 14 {
                    stream(l, c, t.id, final, "past its end");
                    print("  and bytes past its end: ", after(l, c, 12));
                }
            }
            finish(l, c);
        }
    }
    events.clear();
    for path in ["/late", "/early"] {
        var c = client(l, ctx);
        h3client::request(c, 0, "POST", path, false);
        // Its response not acknowledged, a stream the server stopped stays.
        c.mute = path == "/early";
        // Past what's gathered before REQUEST.
        h3client::body(c, 0, 'b', 40000, false);
        rounds(l, c, 5);
        let ci = 0;
        let had = http::h3conns[ci].rx_total;
        if path == "/early" {
            stream(l, c, 0, 50000, "past a gap");
            let k = http::strm_find(http::h3conns[ci], 0);
            print("a request the server stopped: ", http::h3strms[k].rx_stopped, ", bytes past a gap counted ",
                  http::h3conns[ci].rx_total - had > 4000);
        }
        reset(l, c, 0, 500000);
        c.mute = false;
        print("a request after its HEADERS, ", path, ", reset at 500000: events", events, ", ", after(l, c, 4));
        let k .= http::h3conns[ci];
        print("  the connection's bytes: ", k.rx_total >= 500000, ", all taken or skipped ", k.rx_total == k.rx_read);
        events.clear();
        finish(l, c);
    }
    http::net_close(http::h3fds[0]);
    http::release(l.srv);
    tls::free(ctx);
}
