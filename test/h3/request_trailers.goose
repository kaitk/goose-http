// A request's trailers on HTTP/3, its FIN in their packet or a later one
// (RFC 9114, section 4.1): the handler gets them once, with the request or
// with END. Empty trailers are trailers too. After them an unknown frame is
// skipped, and DATA or HEADERS closes the connection with
// H3_FRAME_UNEXPECTED (0x105). Each case takes the last one's place in the
// pools, so nothing of its trailers may be left there.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@b55ecfd414ff4fc7a75abab62f3ddce43b6ab232";
import http.qpack;
import http.tls;
import http.h3;

// A HEADERS frame of the fields, names and values in turn.
fn headers(out: u8[>..]&, fields: const u8[:][:]) {
    var fb: u8[>..] = [];
    http::qpack_begin(fb);
    for i in fields.len / 2 { http::qpack_encode(fb, fields[2 * i], fields[2 * i + 1]); }
    frame(out, 0x01, fb);
}

fn frame(out: u8[>..]&, kind: i64, payload: const u8[:]) {
    http::qv_put(out, kind);
    http::qv_put(out, payload.len);
    out.append(payload);
}

var q = http::H3ServerOf<bool> { ctx: tls::Context { .. }, .. };

// Stream 0 of a connection of its own: a POST with a body of n bytes, then
// each part in a packet of its own, the last with FIN.
fn run(label: const u8[:], n: i64, parts: const u8[:][:]) {
    let ci = http::h3conns.alloc_index(http::H3Conn { live: true, .. });
    let cfg = http::Config { .. };
    let fresh = false;
    var got: u8[>..] = [];
    fn on(ev: http::Event, out: http::Reply) {
        if ev.kind == http::REQUEST {
            format(got, "\n    REQUEST, ", ev.data.len, " bytes", if ev.whole { ", whole" } else { "" });
            if ev.whole { http::respond(out, 204, "", ""); }
        } else if ev.kind == http::END {
            got.append("\n    END");
            http::respond(out, 204, "", "");
        }
        if ev.trailers.len > 0 { format(got, ", trailers ", ev.trailers[..ev.trailers.len - 2]); }
        if ev.kind == http::CLOSED { got.append("\n    CLOSED"); }
    }
    var body: u8[>..] = [];
    body.resize(n, 'a');
    var first: u8[>..] = [];
    headers(first, [":method", "POST", ":scheme", "https", ":path", "/", ":authority", "x"]);
    frame(first, 0x00, body);
    var at = 0;
    for i in -1..parts.len {
        let bytes = if i < 0 { first[..] } else { parts[i] };
        var f: u8[>..] = [];
        http::qv_put(f, if i == parts.len - 1 { 0x0f } else { 0x0e });
        http::qv_put(f, 0);
        http::qv_put(f, at);
        http::qv_put(f, bytes.len);
        f.append(bytes);
        at += bytes.len;
        http::h3_frames(ci, 2, f, 0);
        http::h3_serve_conn(q, ci, cfg, fresh, "", 0) { ev, st, out => on(ev, out); };
    }
    let k = http::strm_find(http::h3conns[ci], 0);
    let st .= http::h3strms[k];
    if http::h3conns[ci].state != http::H3_OPEN {
        format(got, "\n    closed 0x");
        format_int(got, http::h3conns[ci].close_code, 16, 0, '0');
    } else if st.owe_reset {
        got.append("\n    reset 0x");
        format_int(got, st.reset_code, 16, 0, '0');
    }
    assert(k == 0);
    http::h3_kill(q, ci) { ev, st, out => on(ev, out); };
    print("  ", label, ":", got);
}

fn main() {
    var buf: u8[>..] = [];
    // The parts, one after another in buf.
    headers(buf, ["x-t", "v"]);
    let a = buf.len;
    headers(buf, []);
    let b = buf.len;
    frame(buf, 0x00, "abc");
    let c = buf.len;
    frame(buf, 0x00, "");
    let d = buf.len;
    frame(buf, 0x21, "grease");
    let e = buf.len;
    headers(buf, ["x(y", "1"]);
    let all: const u8[:] = buf;
    let t = all[..a];
    let none = all[a..b];
    let data = all[b..c];
    let empty = all[c..d];
    let other = all[d..e];
    let bad = all[e..];
    // The first body is gathered, the second comes in pieces.
    for n in [3, 9000] {
        print("a body of ", n, " bytes:");
        run("no trailers", n, [""]);
        run("trailers with FIN", n, [t]);
        run("trailers, then FIN", n, [t, ""]);
        run("no trailers again", n, [""]);
        run("empty trailers, then FIN", n, [none, ""]);
        run("trailers, then an unknown frame in two parts", n, [t, other[..3], other[3..]]);
        run("trailers, then an unknown frame cut short", n, [t, other[..3], ""]);
        run("trailers, then DATA", n, [t, data]);
        run("trailers, an unknown frame, then DATA of 0 bytes", n, [t, other, empty]);
        run("empty trailers, then DATA", n, [none, data]);
        run("trailers twice", n, [t, t]);
        run("empty trailers, then trailers", n, [none, t]);
        run("malformed trailers, then FIN", n, [bad, ""]);
    }
}
