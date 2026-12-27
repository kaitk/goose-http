// An upload whose packets are lost: with every other one lost across the
// stream's whole window, again and again to its end, a request of 3 MB
// arrives as sent, in packets small enough to leave more gaps than a stream
// notes too, whose packets the server then doesn't acknowledge. One whose
// client never fills the gaps holds its window and its ranges and no more,
// and ends 30 s after its last new bytes. A packet refused for its gap can
// carry other frames before it: sent again, they count once. In simulated
// time, as h3_wait_idle.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@e89c1f045a4a7cef28fa9042dd45fb72b2cddda1";
import http.quic;
import http.tls;
import http.h3;

root struct Loop { srv: http::TlsServer, h3: http::H3Server, cfg: http::Config, now: i64 = 1000 }

var fresh = false;
// The requests begun, and the last one's body so far.
var calls:   i64  = 0;
var got:     i64  = 0;
var as_sent: bool = true;
// The most ranges a stream noted.
var most: i64 = 0;

fn turn(l: Loop&) {
    var p = http::H3Pair<http::OneContext, bool> { t: l.srv, h: l.h3 };
    h3client::settle();
    http::h3_ready(p, 0, l.cfg, fresh, "", l.now) { ev, st, out => handle(ev, out); };
    http::h3_tick(p, l.cfg, fresh, "", l.now) { ev, st, out => handle(ev, out); };
    for s in http::h3strms { most = max(most, s.rx.apart.n); }
}

fn handle(ev: http::Event, out: http::Reply) {
    if ev.kind == http::REQUEST {
        calls++;
        got = 0;
        as_sent = true;
    }
    guard ev.kind == http::REQUEST || ev.kind == http::BODY || ev.kind == http::END else { return; }
    for b, i in ev.data { if b != byte(got + i) { as_sent = false; } }
    got += ev.data.len;
    if ev.kind == http::END || ev.whole { http::respond(out, 200, "text/plain", str(got, " bytes, as sent ", as_sent)); }
}

fn byte(i: i64) -> u8 { ((i * 7 + i / 251) % 256) as! u8 }

fn rounds(l: Loop&, c: h3client::Client&, n: i64, ms: i64) {
    for i in n {
        l.now += ms;
        turn(l);
        h3client::take(c, 0);
    }
}

fn client(l: Loop&, ctx: tls::Context) -> h3client::Client {
    var c = h3client::open(ctx, l.cfg.port, h3client::Hello { .. });
    for i in 200 {
        guard !c.confirmed else { break; }
        l.now += 5;
        turn(l);
        h3client::take(c, 1);
    }
    assert(c.confirmed);
    c.stream_credit = http::H3_FIRST_STREAM_WINDOW;
    c.credit = http::H3_FIRST_CONN_WINDOW;
    return c;
}

// The request stream's bytes: HEADERS, and n bytes of body in one DATA frame.
fn stream_of(n: i64) -> u8[>..] {
    var fb: u8[>..] = [];
    http::qpack_begin(fb);
    http::qpack_encode(fb, ":method", "POST");
    http::qpack_encode(fb, ":scheme", "https");
    http::qpack_encode(fb, ":path", "/");
    http::qpack_encode(fb, ":authority", "localhost");
    var body: u8[>..] = [];
    for i in n { body.push(byte(i)); }
    var w: u8[>..] = [];
    h3client::frame(w, 1, fb);
    h3client::frame(w, 0, body);
    return w;
}

fn piece(id: i64, bytes: const u8[:], at: i64, size: i64) -> u8[>..] {
    let n = min(size, bytes.len - at);
    var f: u8[>..] = [];
    http::quic_write_stream_head(f, id, at, n, at + n == bytes.len);
    f.append(bytes[at..at + n]);
    return f;
}

// Sends bytes on stream 0 in packets of size: every odd one the window
// allows, then, with fill, what isn't acknowledged. How many rounds it took.
fn upload(l: Loop&, c: h3client::Client&, bytes: const u8[:], size: i64, fill: bool) -> i64 {
    let pieces = (bytes.len + size - 1) / size;
    // The number of the packet that carried each piece last; -1 for none.
    var pns: i64[>..] = [];
    pns.resize(pieces, -1);
    var fresh_from = 0;
    var n = 0;
    while n < 100 {
        n++;
        let window = min(c.stream_credit, c.credit);
        var i = fresh_from;
        while i < pieces && min((i + 1) * size, bytes.len) <= window {
            if i % 2 == 1 {
                pns[i] = c.next_pn[2];
                h3client::send(c, 2, piece(0, bytes, i * size, size));
            }
            i++;
            if i % 32 == 0 { rounds(l, c, 1, 1); }
        }
        fresh_from = i;
        rounds(l, c, 3, 30);
        if !fill { return n; }
        var left = 0;
        for j in fresh_from {
            if pns[j] >= 0 && pns[j] < c.acked.len && c.acked[pns[j]] { continue; }
            left++;
            pns[j] = c.next_pn[2];
            h3client::send(c, 2, piece(0, bytes, j * size, size));
            if left % 16 == 0 { rounds(l, c, 1, 1); }
        }
        rounds(l, c, 3, 30);
        if left == 0 && fresh_from == pieces { return n; }
        assert(!c.closed);
    }
    return n;
}

fn finish(l: Loop&, c: h3client::Client&) {
    if http::h3open > 0 { h3client::leave(c); }
    rounds(l, c, 200, 50);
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
        srv: http::tls_server(ctx), h3: http::h3_server(),
        cfg: http::Config { port: port, h3: true, max_conns: 8, max_body: 4 << 20, .. }, ..
    };
    http::h3max_conns = 8;
    let a, ok = http::address("127.0.0.1");
    http::h3fds.push(http::net_udp_open(a.ip, port, 0));
    assert(ok && http::h3fds[0] >= 0);

    let whole = stream_of(3000000);
    for size in [1100, 500] {
        most = 0;
        var c = client(l, ctx);
        let n = upload(l, c, whole, size, true);
        print("3 MB in packets of ", size, ", every other one lost: ", h3client::answer(c, 0), ", at most ", most, " gaps",
              if most == http::H3_APART { ", all it notes" } else { "" }, ", done ", n < 100);
        finish(l, c);
    }

    most = 0;
    var c = client(l, ctx);
    upload(l, c, whole, 500, false);
    let st .= http::h3strms[http::strm_find(http::h3conns[0], 0)];
    print("gaps never filled: ", most, " ranges, their run ", st.rx.apart.cap, ", its bytes' ", st.rx.data.cap, " of ", st.rx.max);
    let from = l.now;
    // It sends its last piece again and again meanwhile, for a gap of its own.
    while http::h3open > 0 && !c.closed && l.now < from + 100000 {
        h3client::send(c, 2, piece(0, whole, 1040000, 100));
        rounds(l, c, 1, 1000);
    }
    print("  closed after ", (l.now - from) / 1000, " s, by the application ", c.closed_app, " with ", c.code);
    finish(l, c);

    var d = client(l, ctx);
    upload(l, d, whole, 500, false);
    calls = 0;
    // A whole request on stream 4, then a piece past one more gap.
    let small = stream_of(10);
    var both = piece(4, small, 0, 1000);
    both.append(piece(0, whole, 1040000, 100));
    for i in 3 {
        let pn = d.next_pn[2];
        h3client::send(d, 2, both);
        rounds(l, d, 3, 30);
        print("a request before a refused frame: acknowledged ", pn < d.acked.len && d.acked[pn], ", calls ", calls, ", ",
              h3client::answer(d, 4));
    }
    finish(l, d);
    http::net_close(http::h3fds[0]);
    http::release(l.srv);
    tls::free(ctx);
}
