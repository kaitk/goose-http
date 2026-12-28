// What HTTP/3's clients hold under Config.memory_budget, in simulated time.
// Past the worker's share, the connection that has gone longest without its
// pace is ended with H3_EXCESSIVE_LOAD, its exchanges given CLOSED once, and
// one that takes its responses stays. A client that acknowledges a packet
// now and then goes before a slow one that takes all it's sent. What comes
// later for a connection ended opens none and gets no answer. The only
// connection that holds much stays, and what counts as much falls as others
// go. Between HTTP/3 and TCP the side with more than half the share gives
// way, a stalled connection first.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@bf2d6f471fd79b9391834226e51a39e3b308cf2d";
import http.quic;
import http.tls;
import http.h3;

let MIB:   i64 = 1 << 20;
let SHARE: i64 = 12 * MIB;

root struct Loop {
    srv: http::TlsServer,
    h3:  http::H3Server,
    cfg: http::Config,
    now: i64 = 1000,
    // The most HTTP/3 held after a turn.
    most: i64 = 0,
}

var fresh = false;
var closed = 0;

// /later waits; another path is the length of its answer.
fn handle(ev: http::Event, out: http::Reply) {
    if ev.kind == http::CLOSED { closed++; }
    if ev.kind != http::REQUEST { return; }
    if ev.req.target == "/later" {
        http::later(out, 600000);
        return;
    }
    let n, _ = parse_int(ev.req.target[1..]);
    var b: u8[>..] = [];
    push_n(b, 'x', n);
    http::respond(out, 200, "text/plain", b);
}

fn held(l: Loop&) -> i64 { http::h3_fixed(l.h3) + http::h3long_live }

fn turn(l: Loop&) {
    var p = http::H3Pair<http::OneContext, bool> { t: l.srv, h: l.h3 };
    h3client::settle();
    http::h3_ready(p, 0, l.cfg, fresh, "", l.now) { ev, st, out => handle(ev, out); };
    http::h3_tick(p, l.cfg, fresh, "", l.now) { ev, st, out => handle(ev, out); };
    l.most = max(l.most, held(l));
}

fn step(l: Loop&, c: h3client::Client&, ms: i64 = 5) {
    l.now += ms;
    turn(l);
    h3client::take(c, 1);
}

fn client(l: Loop&, ctx: tls::Context) -> h3client::Client {
    var c = h3client::open(ctx, l.cfg.port, h3client::Hello { window: 1 << 24, .. });
    for i in 40 {
        guard !c.confirmed else { break; }
        step(l, c);
    }
    assert(c.confirmed);
    c.skim = true;
    return c;
}

fn got(c: h3client::Client&, id: i64) -> i64 { h3client::stream(c, id).len }

// Ends the server's connections, and starts again with none.
fn over(l: Loop&) {
    for i in 5 {
        l.now += 5;
        turn(l);
    }
    l.now += 700000;
    turn(l);
    l.now += 10000;
    turn(l);
    assert(http::h3open == 0 && held(l) - http::h3_fixed(l.h3) < 64 * 1024);
    closed = 0;
    l.most = 0;
}

// Clients that ask for a megabyte each and acknowledge none of it, beside
// one that takes a megabyte over and over.
fn stalled(l: Loop&, ctx: tls::Context) {
    var moving = client(l, ctx);
    var cs:    h3client::Client[>..] = [];
    var order: u8[>..]               = [];
    var gone = 0;
    var id = 0;
    for i in 16 {
        cs.push(client(l, ctx));
        let c .= cs[i];
        c.silent = true;
        h3client::request(c, 0, "GET", "/later");
        h3client::request(c, 4, "GET", "/1000000");
        h3client::request(moving, id, "GET", "/1000000");
        for j in 60 {
            step(l, moving);
            if h3client::stream(moving, id).fin { break; }
        }
        assert(h3client::stream(moving, id).fin && !moving.closed);
        id += 4;
        for j in cs.len {
            let was = cs[j].closed;
            h3client::take(cs[j], 0);
            if cs[j].closed && !was {
                assert(cs[j].code == http::H3_EXCESSIVE_LOAD);
                gone++;
                format(order, " ", j);
            }
        }
    }
    print("16 stalled beside one that moves: ended", order, "; CLOSED ", closed == gone, "; the other's responses whole; held at most the share ",
          l.most <= SHARE);

    // What comes late for the first that went: its Initial again, and a
    // packet of 1-RTT.
    let c .= cs[0];
    let open = http::h3open;
    c.closed = false;
    h3client::send_ping(c);
    c.dcid.clear();
    c.dcid.append(c.odcid);
    h3client::again(c);
    for i in 3 { turn(l); }
    print("packets that come late: connections more ", http::h3open - open, ", answered ", h3client::take(c, 20));
    for &x in cs { h3client::close(x); }
    h3client::leave(moving);
    turn(l);
    h3client::close(moving);
    over(l);
}

// Two clients that have a megabyte in flight, one of which acknowledges a
// packet every 100 ms, and one all it has every 300 ms, on a slower path.
fn trickling(l: Loop&, ctx: tls::Context) {
    var a = client(l, ctx);
    var b = client(l, ctx);
    for id in [0, 4, 8, 12] {
        h3client::request(a, id, "GET", "/1000000");
        h3client::request(b, id, "GET", "/1000000");
    }
    a.silent = true;
    var pn = a.recv[2].r[0].hi;
    // 100 ms pass, i of them so far.
    fn beat(i: i64) {
        l.now += 100;
        turn(l);
        h3client::take(a, 0);
        pn++;
        if !a.closed {
            var f: u8[>..] = [http::QF_ACK];
            http::qv_put(f, pn);
            f.append("\x00\x00\x00");
            h3client::send(a, 2, f);
        }
        if i % 3 == 0 { h3client::take(b, 0); }
    }
    for i in 100 { beat(i); }
    let slow = got(b, 0) + got(b, 4) + got(b, 8) + got(b, 12);
    print("a packet acknowledged every 100 ms, beside a slow client: open both ", !a.closed && !b.closed,
          ", the slow one took more than 2 MB ", slow > 2000000);
    // Others come, which take what they get.
    var cs: h3client::Client[>..] = [];
    for i in 8 {
        cs.push(client(l, ctx));
        cs[i].silent = true;
        h3client::request(cs[i], 0, "GET", "/1500000");
        beat(100 + i);
        if a.closed || b.closed { break; }
    }
    print("  room needed: the first ended ", a.closed && a.code == http::H3_EXCESSIVE_LOAD, ", the slow one ", b.closed);
    for &x in cs { h3client::close(x); }
    h3client::close(a);
    h3client::close(b);
    over(l);
}

// Two clients with n bytes each to come, the first stalled for 5 s where
// still says so and else both moving, beside TCP charges of tcp bytes, whose
// stillest client moved at_ago ms ago: whether TCP gives way, and which of the
// two are ended.
fn sides(l: Loop&, ctx: tls::Context, what: const u8[:], n: const u8[:], tcp: i64, at_ago: i64, still: bool) {
    var a = client(l, ctx);
    var b = client(l, ctx);
    a.silent = true;
    h3client::request(a, 0, "GET", n);
    step(l, a);
    if still { l.now += 5000; }
    h3client::request(b, 0, "GET", n);
    step(l, b);
    var p = http::H3Pair<http::OneContext, bool> { t: l.srv, h: l.h3 };
    assert(!http::h3_over(p));
    http::blocked_held = tcp;
    assert(http::h3_over(p));
    let gives = http::h3_make_room(p, l.now - at_ago, l.now) { ev, st, out => handle(ev, out); };
    http::h3_send_now();
    http::blocked_held = 0;
    h3client::take(a, 0);
    h3client::take(b, 0);
    print("  ", what, ": TCP gives way ", gives, ", ended ", if a.closed { "the first " } else { "" }, if b.closed { "the second" } else { "" });
    h3client::close(a);
    h3client::close(b);
    over(l);
}

// One client that holds much, one that holds 70 KB, and others with less, all
// stalled, the first the longest: what's enough to be ended falls with each
// that goes, so that one after another does until the rest fits.
fn falling(l: Loop&, ctx: tls::Context) {
    var cs: h3client::Client[>..] = [];
    for path in ["/1500000", "/100000", "/40000", "/40000", "/40000", "/40000", "/4000", "/4000", "/4000", "/4000", "/4000", "/4000"] {
        cs.push(client(l, ctx));
        let c .= cs[cs.len - 1];
        c.silent = true;
        h3client::request(c, 0, "GET", path);
        step(l, c, 10);
    }
    l.now += 3000;
    // Room for 280 KB of what they hold, some 1.9 MB: the two largest alone
    // hold 64 KB, and their mean is more, until the first is gone.
    let share = http::blocked_share;
    http::blocked_share = (http::h3_fixed(l.h3) + 280000) * 16 / 15;
    var p = http::H3Pair<http::OneContext, bool> { t: l.srv, h: l.h3 };
    assert(http::h3_past(l.h3, 0) && !http::h3_crammed(l.h3));
    http::h3_make_room(p, -1, l.now) { ev, st, out => handle(ev, out); };
    http::h3_send_now();
    print("one large, and others of less: fits after ", !http::h3_past(l.h3, 0), "; ended");
    http::blocked_share = share;
    for i in cs.len {
        h3client::take(cs[i], 0);
        if cs[i].closed { print("  ", i, ": ", cs[i].code == http::H3_EXCESSIVE_LOAD); }
        h3client::close(cs[i]);
    }
    over(l);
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
        srv: http::tls_server(ctx), h3: http::h3_server(),
        cfg: http::Config { port: port, h3: true, max_conns: 64, mail_slots: 4, max_waiting: 64, .. }, ..
    };
    let box, err = http::open_waiting(l.cfg, 0);
    assert(err.code == 0);
    http::timer_reset(http::wait_timers, 64);
    assert(random_bytes(http::h3token_key));
    let a, ok = http::address("127.0.0.1");
    http::h3fds.push(http::net_udp_open(a.ip, port, 0));
    assert(ok && http::h3fds[0] >= 0);
    http::blocked_share = SHARE;
    http::h3_budget(l.cfg);

    stalled(l, ctx);
    trickling(l, ctx);

    // One response larger than the share, with nothing else to end: it's
    // sent whole.
    var c = client(l, ctx);
    h3client::request(c, 0, "GET", "/14000000");
    for i in 400 {
        step(l, c);
        if h3client::stream(c, 0).fin { break; }
    }
    print("one of 14 MB alone: whole ", h3client::stream(c, 0).fin && got(c, 0) > 14000000, ", held past the share ", l.most > SHARE);
    h3client::close(c);
    over(l);

    falling(l, ctx);

    http::blocked_share = 24 * MIB;
    http::h3_budget(l.cfg);
    print("TCP over half the share:");
    let most = 18 * MIB;
    sides(l, ctx, "TCP's stalled", "/2000000", most, 5000, false);
    sides(l, ctx, "HTTP/3's stalled", "/2000000", most, 0, true);
    sides(l, ctx, "both stalled", "/2000000", most, 5000, true);
    sides(l, ctx, "both moving", "/2000000", most, 0, false);
    print("HTTP/3 over half:");
    sides(l, ctx, "TCP's stalled", "/8000000", 9 * MIB, 5000, false);
    sides(l, ctx, "HTTP/3's stalled", "/8000000", 9 * MIB, 0, true);
    sides(l, ctx, "both stalled", "/8000000", 9 * MIB, 5000, true);
    sides(l, ctx, "both moving", "/8000000", 9 * MIB, 0, false);

    http::net_close(http::h3fds[0]);
    http::release(l.srv);
    tls::free(ctx);
}
