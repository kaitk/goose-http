// A request body on HTTP/3 without a content-length, its length known only
// at its end, is gathered by http::gather as HTTP/1.1's chunked body is: up
// to the handler's limit, and refused with 413 past it. A handler that
// answers at REQUEST gets none of it.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@b55ecfd414ff4fc7a75abab62f3ddce43b6ab232";
import http.qpack;
import http.tls;
import http.h3;

struct St { body: http::Gather = http::Gather { .. } }

let LIMIT = 65536;

fn frame(out: u8[>..]&, kind: i64, payload: const u8[:]) {
    http::qv_put(out, kind);
    http::qv_put(out, payload.len);
    out.append(payload);
}

// The BODY calls a handler that answered at REQUEST got.
var late_bodies = 0;

// A POST of n bytes in DATA frames of 16 KB, with FIN: the response's status
// and body. With early, the handler answers at REQUEST, and gets no BODY
// after.
fn post(n: i64, early: bool = false) {
    let fields = [":method", "POST", ":scheme", "https", ":path", "/", ":authority", "x"];
    var fb: u8[>..] = [];
    http::qpack_begin(fb);
    for i in fields.len / 2 { http::qpack_encode(fb, fields[2 * i], fields[2 * i + 1]); }
    var frames: u8[>..] = [];
    frame(frames, 0x01, fb);
    var body: u8[>..] = [];
    for i in n { body.push(('a' + i % 26) as u8); }
    var at = 0;
    while at < n {
        let end = min(at + 16384, n);
        frame(frames, 0x00, body[at..end]);
        at = end;
    }
    let ci = http::h3conns.alloc_index(http::H3Conn { live: true, .. });
    var q = http::H3ServerOf<St> { ctx: tls::Context { .. }, .. };
    let cfg = http::Config { .. };
    let fresh = St { .. };
    var b: u8[>..] = [];
    http::qv_put(b, 0x0b);
    http::qv_put(b, 0);
    http::qv_put(b, frames.len);
    b.append(frames);
    http::h3_frames(ci, 2, b, 0);
    late_bodies = 0;
    http::h3_serve_conn(q, ci, cfg, fresh, "", 0) { ev, st, out =>
        if early {
            if ev.kind == http::REQUEST { http::respond(out, 200, "text/plain", "early"); }
            else if ev.kind == http::BODY { late_bodies++; }
        } else {
            http::gather(ev, st.body, out, LIMIT) { req, data, o =>
                http::respond(o, 200, "text/plain", str("gathered ", data.len, ", ", if data == body { "same" } else { "differs" }));
            };
        }
    };
    let st .= http::h3strms[http::strm_find(http::h3conns[ci], 0)];
    let sent = http::tx_bytes(st.tx, 0, st.tx.end);
    var r = http::QRd { at: 0, bad: false };
    var got: u8[>..] = [];
    while r.at < sent.len {
        let kind = http::qv(sent, r);
        let len = http::qv(sent, r);
        let payload = sent[r.at..r.at + len];
        r.at += len;
        if kind == 0x01 {
            var huff: u8[>..] = [];
            http::qpack_decode(payload, huff) { name, value =>
                if name == ":status" { format(got, "status ", value); }
            };
        } else if kind == 0x00 {
            format(got, ", '", payload, "'");
        }
    }
    print(n, " bytes: ", got);
    if early { print("  BODY after the response: ", late_bodies); }
}

fn main() {
    post(LIMIT);
    post(LIMIT + 1);
    post(LIMIT, true);
}
