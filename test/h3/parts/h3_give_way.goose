// The cap on QUIC connections, 3 here: a new client takes the place of the
// one quiet longest, once a Retry has shown its address. One with a request
// unfinished keeps its place, and a flood of Initials from
// addresses that never answer ends none. With none quiet, a new client hears
// nothing, not even a Retry, whose token would run out, and connects once one
// is quiet. In simulated time, as h3_retry.
namespace h3_give_way;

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
var ended = 0;

fn turn(l: Loop&) {
    var p = http::H3Pair<http::OneContext, bool> { t: l.srv, h: l.h3 };
    h3client::settle();
    http::h3_ready(p, 0, l.cfg, fresh, "", l.now) { ev, st, out => handle(ev, out); };
    http::h3_tick(p, l.cfg, fresh, "", l.now) { ev, st, out => handle(ev, out); };
}

fn handle(ev: http::Event, out: http::Reply) {
    if ev.kind == http::CLOSED { ended++; }
    if ev.kind == http::REQUEST { http::respond(out, 200, "text/plain", "hello"); }
}

fn rounds(l: Loop&, c: h3client::Client&, n: i64) {
    for i in n {
        l.now += 5;
        turn(l);
        h3client::take(c, 1);
    }
}

// The worker looks for quiet connections again once a sweep, each second.
fn sweep(l: Loop&) {
    l.now += 1000;
    turn(l);
}

fn open(l: Loop&, ctx: tls::Context) -> h3client::Client {
    return h3client::open(ctx, l.cfg.port, h3client::Hello { .. });
}

// Whether c connects.
fn connects(l: Loop&, c: h3client::Client&) -> bool {
    for i in 40 {
        guard !c.confirmed else { break; }
        rounds(l, c, 1);
    }
    return c.confirmed;
}

fn get(l: Loop&, c: h3client::Client&, id: i64) -> u8[>..] {
    h3client::request(c, id, "GET", "/");
    rounds(l, c, 5);
    return h3client::answer(c, id);
}

// What c, which reads what has come, was told.
fn told(l: Loop&, c: h3client::Client&) -> u8[>..] {
    rounds(l, c, 3);
    var out: u8[>..] = [];
    if c.closed { format(out, "closed ", c.code, ", application's ", c.closed_app); } else { out.append("kept"); }
    return out;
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
        srv: http::tls_server(ctx), h3: http::h3_server(), cfg: http::Config { port: port, h3: true, max_conns: 3, .. }, ..
    };
    http::h3max_conns = 3;
    assert(random_bytes(http::h3token_key));
    let a, ok = http::address("127.0.0.1");
    http::h3fds.push(http::net_udp_open(a.ip, port, 0));
    assert(ok && http::h3fds[0] >= 0);

    // The first to connect has a request without its end, and is the one that
    // moved longest ago.
    var busy = open(l, ctx);
    print("three clients: ", connects(l, busy));
    h3client::request(busy, 0, "POST", "/", false);
    rounds(l, busy, 5);
    var old = open(l, ctx);
    print("  ", connects(l, old), ", ", get(l, old, 0));
    var young = open(l, ctx);
    print("  ", connects(l, young), ", ", get(l, young, 0), ", open ", http::h3open);

    for i in 200 {
        var f = open(l, ctx);
        f.held = true;
        turn(l);
        h3client::close(f);
    }
    print("200 Initials: open ", http::h3open, ", CLOSED ", ended);
    print("  the busy one ", told(l, busy), ", the older ", told(l, old), ", the younger ", told(l, young));

    var next = open(l, ctx);
    print("a new client: connects ", connects(l, next), ", retries ", next.retries, ", ", get(l, next, 0), ", open ", http::h3open);
    print("  the busy one ", told(l, busy), ", the older ", told(l, old), ", the younger ", told(l, young));

    // Now each has a request without its end.
    h3client::request(young, 4, "POST", "/", false);
    rounds(l, young, 5);
    h3client::request(next, 4, "POST", "/", false);
    rounds(l, next, 5);
    var late = open(l, ctx);
    print("with none quiet: connects ", connects(l, late), ", retries ", late.retries, ", open ", http::h3open);
    h3client::send_stream(young, 4, "", true);
    rounds(l, young, 5);
    print("  one's request ends: ", h3client::answer(young, 4));
    sweep(l);
    h3client::again(late);
    print("  and the client that sends again: connects ", connects(l, late), ", retries ", late.retries, ", open ", http::h3open);
    print("  the busy one ", told(l, busy), ", the younger ", told(l, young), ", the one after ", told(l, next));

    // One that a Retry let in, and that goes, isn't let in again by its late
    // Initial, whose token still holds.
    h3client::send_stream(next, 4, "", true);
    rounds(l, next, 5);
    sweep(l);
    var third = open(l, ctx);
    third.held = true;
    rounds(l, third, 2);
    h3client::initial_keys(third);
    var hello: u8[>..] = [];
    http::quic_write_crypto_head(hello, 0, third.hello.len);
    hello.append(third.hello);
    let initial = h3client::sealed(third, 0, hello);
    h3client::put(third, initial);
    print("a third: connects ", connects(l, third), ", open ", http::h3open);
    sweep(l);
    var fourth = open(l, ctx);
    print("  a fourth: connects ", connects(l, fourth), ", ", get(l, fourth, 0));
    sweep(l);
    var fifth = open(l, ctx);
    print("  a fifth: connects ", connects(l, fifth), ", ", get(l, fifth, 0));
    print("  the third ", told(l, third));
    h3client::put(third, initial);
    rounds(l, fifth, 2);
    print("  its Initial comes late: the fourth ", told(l, fourth), ", the fifth ", told(l, fifth), ", open ", http::h3open);

    // Nor does an Initial with a token that holds, and bytes that don't.
    sweep(l);
    var broken = open(l, ctx);
    broken.held = true;
    rounds(l, broken, 2);
    h3client::initial_keys(broken);
    var bytes = h3client::sealed(broken, 0, hello);
    bytes[bytes.len - 1] = bytes[bytes.len - 1] ^ 1;
    h3client::put(broken, bytes);
    rounds(l, broken, 2);
    print("a damaged one with a token: retries ", broken.retries, ", the fourth ", told(l, fourth), ", the fifth ", told(l, fifth), ", open ", http::h3open);
    h3client::again(broken);
    print("  and whole: connects ", connects(l, broken), ", the fourth ", told(l, fourth), ", open ", http::h3open);
    print("CLOSED ", ended);
}
