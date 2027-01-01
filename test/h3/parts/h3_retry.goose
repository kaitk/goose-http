// Address validation: with a quarter of max_conns held by clients whose
// addresses aren't validated, 2 of 8 here, an Initial without a token gets a
// Retry and no connection, so that a flood of them takes no more; a client
// that comes back with the token connects, and the connections there are go
// on. A token that is forged, from another address, or older than 10 s gets
// nothing, and one this server didn't make counts as none. A connection
// whose client never shows its address goes after 10 s, and one that does
// has the handshake's 30. Before that an address is sent at most three times
// what came from it (RFC 9000, section 8.1), however often it's probed. In
// simulated time, as h3_wait_idle.
namespace h3_retry;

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

fn open(l: Loop&, ctx: tls::Context, held: bool = false) -> h3client::Client {
    var c = h3client::open(ctx, l.cfg.port, h3client::Hello { .. });
    c.held = held;
    return c;
}

// Whether c connects.
fn connects(l: Loop&, c: h3client::Client&) -> bool {
    for i in 40 {
        guard !c.confirmed else { break; }
        rounds(l, c, 1);
    }
    return c.confirmed;
}

// The bytes of the datagrams that wait at c, which it doesn't read.
fn bytes(c: h3client::Client&) -> i64 {
    var buf:   u8[2048] = [0; 2048];
    var sizes: i32[1]   = [0];
    var from = [c.to];
    var n = 0;
    h3client::settle();
    while http::net_udp_recv(c.fd, buf, 2048, sizes, from) == 1 { n += sizes[0]; }
    return n;
}

fn get(l: Loop&, c: h3client::Client&, id: i64) -> u8[>..] {
    h3client::request(c, id, "GET", "/");
    rounds(l, c, 5);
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

    var first = open(l, ctx);
    print("a client before the flood: connects ", connects(l, first), ", retries ", first.retries, ", ", get(l, first, 0));

    // One Initial of 1,200 bytes, and nothing after it. This chain, for enough
    // names, takes more than three times that.
    var long: u8[>..] = [];
    let name: const u8[:] = "nnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnnn";
    let again = tls::run() {
        let k = tls::key_generate(tls::P256);
        long = tls::self_signed(k, [name; 80], 1);
        key = tls::key_pem(k);
        tls::free(k);
    };
    assert(again.len == 0);
    let long_ctx, long_made = tls::server(long, key, ["h3"]);
    assert(long_made);
    var wordy = Loop { srv: http::tls_server(long_ctx), h3: http::h3_server(), cfg: l.cfg, now: l.now };
    var victim = open(l, ctx);
    var got = 0;
    for i in 105 {
        wordy.now += 100;
        turn(wordy);
        got += bytes(victim);
    }
    print("an address that shows nothing for 10 s: sent past 2,400 bytes ", got > 2400, ", past 3,600 ", got > 3600, ", open ", http::h3open);
    h3client::close(victim);
    l.now = wordy.now;

    for i in 200 {
        var f = open(l, ctx);
        turn(l);
        h3client::close(f);
    }
    print("200 Initials: open ", http::h3open, ", unproven ", http::h3unproven, ", slots ever used ", http::h3conns.len);
    print("  the one before them: ", get(l, first, 4));

    var c = open(l, ctx);
    print("a client: connects ", connects(l, c), ", retries ", c.retries, ", ", get(l, c, 0));
    print("  its first connection ID ", h3client::param(c, http::QT_ORIGINAL_DCID) == c.odcid, ", the Retry's ",
          h3client::param(c, http::QT_RETRY_SCID).len == 8, ", the server's own ",
          h3client::param(c, http::QT_INITIAL_SCID) == c.dcid);
    print("  open ", http::h3open, ", unproven ", http::h3unproven);
    print("  and without a Retry none is named: ", h3client::param(first, http::QT_RETRY_SCID).len == 0);

    var forged = open(l, ctx, true);
    rounds(l, forged, 2);
    for i in forged.token.len {
        forged.token[i] = forged.token[i] ^ 1;
        h3client::again(forged);
        turn(l);
        forged.token[i] = forged.token[i] ^ 1;
        assert(http::h3open == 4);
    }
    h3client::take(forged, 10);
    // Changed in its first byte, it's of another kind, which counts as none.
    print("a token changed in any byte: open ", http::h3open, ", retries ", forged.retries);
    var thief = open(l, ctx, true);
    rounds(l, thief, 2);
    let own = thief.token;
    let own_dcid = thief.dcid;
    thief.token = forged.token;
    thief.dcid = forged.dcid;
    h3client::again(thief);
    rounds(l, thief, 2);
    print("another address's: open ", http::h3open);
    thief.token = own;
    thief.dcid = forged.dcid;
    h3client::again(thief);
    rounds(l, thief, 2);
    print("its own at another connection ID: open ", http::h3open);
    thief.dcid = own_dcid;
    h3client::again(thief);
    print("its own: connects ", connects(l, thief), ", open ", http::h3open);

    var strange = open(l, ctx, true);
    strange.token.append("another server's token");
    h3client::again(strange);
    rounds(l, strange, 2);
    print("another server's: retries ", strange.retries, ", open ", http::h3open);

    var late = open(l, ctx, true);
    rounds(l, late, 2);
    // The flood's two go meanwhile, and these answer.
    l.now += 10050;
    rounds(l, first, 5);
    print("10 s later: open ", http::h3open, ", unproven ", http::h3unproven);
    h3client::again(late);
    rounds(l, late, 2);
    print("  a token from before: open ", http::h3open);
    var after = open(l, ctx);
    print("  a new client: connects ", connects(l, after), ", retries ", after.retries, ", ", get(l, after, 0));
    print("  the first: ", get(l, first, 8));
}
