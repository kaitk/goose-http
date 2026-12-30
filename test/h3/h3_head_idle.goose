// What of an HTTP/3 request keeps its connection past 30 s: as on h2, a head
// that comes in pieces moves nothing until it's whole, and neither do
// trailers, a frame's type and length, or an unknown frame, however long it
// is skipped. Each new byte of a body does, also while its handler waits.
// Each case sends its parts 10 s apart, and h3_expire runs between them, with
// QUIC's own idle timeout out of the way, as each packet restarts it.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.qpack;
import http.tls;
import http.h3;

fn frame(out: u8[>..]&, kind: i64, payload: const u8[:]) {
    http::qv_put(out, kind);
    http::qv_put(out, payload.len);
    out.append(payload);
}

fn headers(out: u8[>..]&, fields: const u8[:][:]) {
    var fb: u8[>..] = [];
    http::qpack_begin(fb);
    for i in fields.len / 2 { http::qpack_encode(fb, fields[2 * i], fields[2 * i + 1]); }
    frame(out, 0x01, fb);
}

var q = http::H3ServerOf<bool> { .. };

fn open() -> i64 {
    return http::h3conns.alloc_index(http::H3Conn { live: true, shaken: true, idle_at: 1 << 40, .. });
}

fn turn(ci: i64, now: i64) {
    let cfg = http::Config { .. };
    let fresh = false;
    http::h3_serve_conn(q, ci, cfg, fresh, "", now) { ev, st, out =>
        if ev.kind == http::REQUEST && ev.whole || ev.kind == http::END { http::respond(out, 204, "", ""); }
    };
}

// Bytes at offset off of request stream id, in a packet of their own.
fn send(ci: i64, id: i64, off: i64, bytes: const u8[:], now: i64) {
    var f: u8[>..] = [];
    http::qv_put(f, 0x0e);
    http::qv_put(f, id);
    http::qv_put(f, off);
    http::qv_put(f, bytes.len);
    f.append(bytes);
    http::h3_frames(ci, 2, f, now);
    turn(ci, now);
}

fn show(label: const u8[:], ci: i64, at: i64) {
    let c .= http::h3conns[ci];
    print("  ", label, ": ", if c.state == http::H3_OPEN { "open" } else { "closed" }, " at ", at / 1000,
          " s, last moved at ", c.moved_at / 1000, " s");
}

fn done(ci: i64) { http::h3_kill(q, ci) { ev, st, out => }; }

// Stream 0 of a connection of its own: first at 0 s, then rest, n bytes every
// 10 s, until it closes or 60 s have passed.
fn run(label: const u8[:], first: const u8[:], rest: const u8[:], n: i64) {
    let ci = open();
    if first.len > 0 { send(ci, 0, 0, first, 0); }
    var at = 0;
    var now: i64 = 0;
    while now < 60000 && http::h3conns[ci].state == http::H3_OPEN {
        now += 10000;
        http::h3_expire(ci, now);
        guard http::h3conns[ci].state == http::H3_OPEN && at < rest.len else { continue; }
        let to = min(at + n, rest.len);
        send(ci, 0, first.len + at, rest[at..to], now);
        at = to;
    }
    show(label, ci, now);
    done(ci);
}

fn main() {
    var head: u8[>..] = [];
    headers(head, [":method", "POST", ":scheme", "https", ":path", "/", ":authority", "x"]);
    var body: u8[>..] = [];
    frame(body, 0x00, "0123456789");
    var trailers: u8[>..] = [];
    headers(trailers, ["x-trailer", "value"]);
    var other: u8[>..] = [];
    frame(other, 0x21, "0123456789");
    var small: u8[>..] = [];
    for i in 10 { frame(small, 0x21, ""); }
    var bytes: u8[>..] = [];
    for i in 10 { frame(bytes, 0x00, "x"); }
    var empty: u8[>..] = [];
    for i in 10 { frame(empty, 0x00, ""); }
    var asked: u8[>..] = [];
    asked.append(head);
    asked.append(body);

    print("in pieces, 10 s apart:");
    run("a head", "", head, 1);
    run("a frame's type, in 8 bytes", "", "\xc0\x00\x00\x00\x00\x00\x00\x21", 1);
    run("an unknown frame before the head", "", other, 1);
    run("an unknown frame after it", head, other, 1);
    run("unknown frames of 0 bytes", head, small, 2);
    run("DATA frames of 0 bytes", head, empty, 2);
    run("trailers", asked, trailers, 1);
    run("a head, whole at 20 s", "", head, head.len / 2 + 1);
    run("trailers, whole at 20 s", asked, trailers, trailers.len / 2 + 1);
    run("a DATA frame's payload", asked[..head.len + 2], body[2..], 1);
    run("a body, a DATA frame each time", head, bytes, 3);
    run("a head with a body's first bytes, the rest at 20 s", "", asked, head.len + 4);

    print("past a gap:");
    let ci = open();
    for i in 1..3 { send(ci, 0, i, head[i..i + 1], i * 10000); }
    show("a head without its first byte", ci, 20000);
    send(ci, 0, 0, head, 25000);
    show("and whole", ci, 25000);
    send(ci, 0, head.len, body[..3], 26000);
    send(ci, 0, head.len + 5, body[5..6], 27000);
    show("a body's byte", ci, 27000);
    send(ci, 0, head.len + 5, body[5..6], 28000);
    show("the same again", ci, 28000);
    done(ci);

    print("two streams, a head in pieces on the second:");
    let cj = open();
    send(cj, 0, 0, asked[..head.len + 3], 0);
    for i in 3 { send(cj, 4, i, head[i..i + 1], (i + 1) * 5000); }
    show("the first silent", cj, 15000);
    send(cj, 0, head.len + 3, "1", 20000);
    send(cj, 4, 3, head[3..4], 25000);
    show("the first's body at 20 s", cj, 25000);
    http::h3_expire(cj, 49999);
    show("then", cj, 49999);
    http::h3_expire(cj, 50000);
    show("then", cj, 50000);
    done(cj);

    // As later leaves the exchange, but with no timer.
    print("while the handler waits, a DATA frame each time:");
    let ck = open();
    send(ck, 0, 0, head, 0);
    let k = http::strm_find(http::h3conns[ck], 0);
    let s .= q.ex[k].x.stream;
    s.waiting = true;
    s.wait_ms = 60000;
    turn(ck, 0);
    for i in 2 { send(ck, 0, head.len + 3 * i, bytes[3 * i..3 * i + 3], (i + 1) * 10000); }
    show("held back", ck, 20000);
    q.ex[k].x.stream.waiting = false;
    http::strm_readable(ck, k);
    turn(ck, 25000);
    print("  read at 25 s: ", q.ex[k].received, " bytes");
    show("which moves nothing again", ck, 25000);
    done(ck);

    print("while the connection's queue is full, a DATA frame each time:");
    let cl = open();
    send(cl, 0, 0, head, 0);
    http::h3conns[cl].queued += http::H3_QUEUED + 1;
    for i in 2 { send(cl, 0, head.len + 3 * i, bytes[3 * i..3 * i + 3], (i + 1) * 10000); }
    show("unread", cl, 20000);
    http::h3conns[cl].queued -= http::H3_QUEUED + 1;
    turn(cl, 25000);
    show("read at 25 s", cl, 25000);
    done(cl);
}
