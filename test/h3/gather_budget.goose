// An HTTP/3 body that http::gather is promised as it arrives, and that
// outgrows the worker's gather budget partway: 503 with Retry-After, and
// STOP_SENDING with H3_NO_ERROR for the rest of the request, which the
// response doesn't need, as h2 ends such a stream with RST_STREAM NO_ERROR.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@9e88ffc50a7eee6148d6434f3d368e8fe2644bef";
import http.qpack;
import http.tls;
import http.h3;

struct St { body: http::Gather = http::Gather { .. } }

fn frame(out: u8[>..]&, kind: i64, payload: const u8[:]) {
    http::qv_put(out, kind);
    http::qv_put(out, payload.len);
    out.append(payload);
}

fn main() {
    http::gather_budget(20000);
    let fields = [":method", "POST", ":scheme", "https", ":path", "/", ":authority", "x", "content-length", "60000"];
    var fb: u8[>..] = [];
    http::qpack_begin(fb);
    for i in fields.len / 2 { http::qpack_encode(fb, fields[2 * i], fields[2 * i + 1]); }
    var frames: u8[>..] = [];
    frame(frames, 0x01, fb);
    // 40,000 of the 60,000 bytes, in DATA frames of 10,000, the stream left
    // open.
    var piece: u8[>..] = [];
    piece.resize(10000, 'a');
    for i in 4 { frame(frames, 0x00, piece); }
    let ci = http::h3conns.alloc_index(http::H3Conn { live: true, .. });
    var q = http::H3ServerOf<St> { ctx: tls::Context { .. }, .. };
    let cfg = http::Config { .. };
    let fresh = St { .. };
    var b: u8[>..] = [];
    // A STREAM frame with its offset and length, without FIN.
    http::qv_put(b, 0x0a);
    http::qv_put(b, 0);
    http::qv_put(b, frames.len);
    b.append(frames);
    http::h3_frames(ci, 2, b, 0);
    http::h3_serve_conn(q, ci, cfg, fresh, "", 0) { ev, st, out =>
        http::gather(ev, st.body, out, 1 << 20) { req, data, o => http::respond(o, 200, "text/plain", "gathered"); };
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
                if name == ":status" || name == "retry-after" { format(got, name, " ", value, " "); }
            };
        } else if kind == 0x00 {
            format(got, "and ", payload.len, " bytes of DATA ");
        }
    }
    print("60000 bytes announced, 40000 sent, budget 20000: ", got, if st.tx.fin { "and the stream's end" } else { "open" });
    print("STOP_SENDING owed: ", if st.owe_stop && st.stop_code == http::H3_NO_ERROR { "H3_NO_ERROR" } else { "no" });
    print("promised after: ", http::gather_promised);
}
