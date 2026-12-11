// A 1-RTT packet's frames that break QUIC close the connection with the code
// RFC 9000 names: a packet without frames is a PROTOCOL_VIOLATION (0x0a,
// section 12.4); STOP_SENDING or MAX_STREAM_DATA for a stream this side
// hasn't opened a STREAM_STATE_ERROR (0x05, sections 19.5 and 19.10); and
// STREAMS_BLOCKED past 2^60 a FRAME_ENCODING_ERROR (0x07, section 19.14).
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@9e88ffc50a7eee6148d6434f3d368e8fe2644bef";
import http.tls;
import http.h3;

fn frames(label: const u8[:], b: const u8[:]) {
    let ci = http::h3conns.alloc_index(http::H3Conn { live: true, .. });
    http::h3_frames(ci, 2, b, 0);
    let c .= http::h3conns[ci];
    if c.state == http::H3_OPEN { print(label, ": open"); }
    else { print(label, ": closed 0x", hex(c.close_code)); }
}

fn hex(v: i64) -> u8[>..] {
    var out: u8[>..] = [];
    format_int(out, v, 16, 0, '0');
    return out;
}

// A frame of the type and fields, each a variable-length integer.
fn frame(t: i64, fields: const i64[:]) -> u8[>..] {
    var b: u8[>..] = [];
    http::qv_put(b, t);
    for v in fields { http::qv_put(b, v); }
    return b;
}

fn main() {
    frames("no frames", "");
    frames("PING", frame(0x01, []));
    // Stream 101 would be this side's bidirectional one, which it never
    // opens; stream 0 is the client's, which a frame may open.
    frames("STOP_SENDING, stream 101", frame(0x05, [101, 0]));
    frames("STOP_SENDING, stream 0", frame(0x05, [0, 0]));
    frames("MAX_STREAM_DATA, stream 101", frame(0x11, [101, 1000000]));
    frames("MAX_STREAM_DATA, stream 0", frame(0x11, [0, 1000000]));
    frames("STREAMS_BLOCKED, 2^60 + 1", frame(0x16, [(1 << 60) + 1]));
    frames("STREAMS_BLOCKED, 2^60", frame(0x17, [1 << 60]));
}
