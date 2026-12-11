// A client's QPACK streams close the connection with the code RFC 9204
// names. This side offers no dynamic table, so the encoder may only set its
// capacity to 0, and a larger one is a QPACK_ENCODER_STREAM_ERROR (0x201,
// section 4.3.1); the decoder may only cancel streams, and an Insert Count
// Increment or Section Acknowledgment is a QPACK_DECODER_STREAM_ERROR (0x202,
// sections 4.4.1 and 4.4.3). A stream that ends, even inside an instruction,
// is H3_CLOSED_CRITICAL_STREAM (0x104, section 4.2).
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@9e88ffc50a7eee6148d6434f3d368e8fe2644bef";
import http.tls;
import http.h3;

// The client's stream 2 of the type and bytes, and how the connection stands
// after it.
fn uni(label: const u8[:], kind: i64, bytes: const u8[:], fin: bool) {
    let ci = http::h3conns.alloc_index(http::H3Conn { live: true, .. });
    var q = http::H3ServerOf<bool> { ctx: tls::Context { .. }, .. };
    let cfg = http::Config { .. };
    let fresh = false;
    var s: u8[>..] = [];
    http::qv_put(s, kind);
    s.append(bytes);
    // STREAM, with a length, on the client's stream 2.
    var b: u8[>..] = [];
    http::qv_put(b, if fin { 0x0b } else { 0x0a });
    http::qv_put(b, 2);
    http::qv_put(b, s.len);
    b.append(s);
    http::h3_frames(ci, 2, b, 0);
    http::h3_serve_conn(q, ci, cfg, fresh, "", 0) { ev, st, out => };
    let c .= http::h3conns[ci];
    if c.state == http::H3_OPEN { print(label, ": open"); }
    else { print(label, ": closed 0x", hex(c.close_code)); }
}

fn hex(v: i64) -> u8[>..] {
    var out: u8[>..] = [];
    format_int(out, v, 16, 0, '0');
    return out;
}

fn main() {
    uni("encoder, capacity 0", 0x02, "\x20", false);
    uni("encoder, capacity 1", 0x02, "\x21", false);
    uni("encoder, capacity past the prefix", 0x02, "\x3f\xe1\xc7\xaf\xa0\x25", false);
    uni("encoder, inside a capacity", 0x02, "\x3f\xe1", false);
    uni("encoder, ending inside a capacity", 0x02, "\x3f", true);
    uni("decoder, Stream Cancellation", 0x03, "\x41\x7f\x05", false);
    uni("decoder, Insert Count Increment 0", 0x03, "\x00", false);
    uni("decoder, Insert Count Increment 1", 0x03, "\x01", false);
    uni("decoder, Section Acknowledgment", 0x03, "\x80", false);
    uni("decoder, ending", 0x03, "", true);
}
