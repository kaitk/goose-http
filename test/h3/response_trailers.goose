// A response's trailers on HTTP/3 go as a HEADERS frame after its DATA,
// before the stream's end, their names lowercased and HTTP/1.1's connection
// fields dropped; a response without them ends after its DATA, as before.
// One that http::cut ends is reset instead, whether or not its head went.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@b55ecfd414ff4fc7a75abab62f3ddce43b6ab232";
import http.qpack;
import http.tls;
import http.h3;

struct St { n: i64 = 0 }

fn frame(out: u8[>..]&, kind: i64, payload: const u8[:]) {
    http::qv_put(out, kind);
    http::qv_put(out, payload.len);
    out.append(payload);
}

// A GET of path, and the frames of its response, each on a line.
fn get(path: const u8[:]) {
    print(path, ":");
    let fields = [":method", "GET", ":scheme", "https", ":path", path, ":authority", "x"];
    var fb: u8[>..] = [];
    http::qpack_begin(fb);
    for i in fields.len / 2 { http::qpack_encode(fb, fields[2 * i], fields[2 * i + 1]); }
    var frames: u8[>..] = [];
    frame(frames, 0x01, fb);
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
    http::h3_serve_conn(q, ci, cfg, fresh, "", 0) { ev, st, out =>
        guard ev.kind == http::REQUEST else { return; }
        http::begin(out, 200, -1);
        http::field(out, "Content-Type", "application/grpc");
        if ev.req.target != "/cut-early" { http::send(out, "body"); }
        if ev.req.target == "/cut" || ev.req.target == "/cut-early" { http::cut(out); }
        http::end(out, if ev.req.target == "/trailers" { "Grpc-Status: 0\r\nGrpc-Message: ok\r\nConnection: x\r\n" }
                       else { "" });
    };
    let st .= http::h3strms[http::strm_find(http::h3conns[ci], 0)];
    let sent = http::tx_bytes(st.tx, 0, st.tx.end);
    var r = http::QRd { at: 0, bad: false };
    while r.at < sent.len {
        let kind = http::qv(sent, r);
        let len = http::qv(sent, r);
        let payload = sent[r.at..r.at + len];
        r.at += len;
        var line: u8[>..] = [];
        if kind == 0x01 {
            line.append("  HEADERS");
            var huff: u8[>..] = [];
            http::qpack_decode(payload, huff) { name, value =>
                if name != "date" { format(line, " ", name, "=", value); }
            };
        } else if kind == 0x00 {
            format(line, "  DATA '", payload, "'");
        } else {
            format(line, "  frame ", kind);
        }
        print(line);
    }
    print("  end: ", st.tx.fin);
    // H3_REQUEST_CANCELLED, 268, both ways, and no GOAWAY: the connection
    // stays for its other streams.
    if st.tx_stopped {
        print("  reset: ", st.reset_code, " owed: ", st.owe_reset, ", stop: ", st.stop_code, " owed: ", st.owe_stop);
    }
    if http::h3conns[ci].goaway_owed { print("  goaway"); }
}

fn main() {
    get("/trailers");
    get("/none");
    get("/cut");
    get("/cut-early");
}
