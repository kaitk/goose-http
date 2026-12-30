// A client's control stream closes the connection with the code RFC 9114
// names: a frame whose payload ends inside a field, or goes on past its last,
// with H3_FRAME_ERROR (0x106, section 7.1); an HTTP/2 setting, or a setting
// twice, with H3_SETTINGS_ERROR (0x109, section 7.2.4.1); and a MAX_PUSH_ID
// that falls or a GOAWAY that rises with H3_ID_ERROR (0x108, sections 7.2.7
// and 5.2). What a client may announce or open is bound: a frame there of
// more than 64 KiB, or HEADERS of more than 2 * max_head + 1 KiB, closes with
// H3_EXCESSIVE_LOAD (0x107) before its payload is waited for, and a stream past
// the limits, 128 for requests and 8 others, with STREAM_LIMIT_ERROR (0x4).
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;
import http.h3;

// A frame of the type and payload.
fn frame(out: u8[>..]&, t: i64, payload: const u8[:]) {
    http::qv_put(out, t);
    http::qv_put(out, payload.len);
    out.append(payload);
}

// A control stream of the frames after an empty SETTINGS, unless the first
// is SETTINGS itself, and how the connection stands after it.
fn control(label: const u8[:], frames: const u8[:]) {
    var s: u8[>..] = [];
    http::qv_put(s, 0x00);
    if frames.len == 0 || frames[0] != 0x04 { frame(s, 0x04, ""); }
    s.append(frames);
    stream(label, 2, s);
}

// How a new connection stands after s on the client's stream id, in a STREAM
// frame with a length and no FIN.
fn stream(label: const u8[:], id: i64, s: const u8[:]) {
    let ci = http::h3conns.alloc_index(http::H3Conn { live: true, .. });
    var q = http::H3ServerOf<bool> { .. };
    let cfg = http::Config { .. };
    let fresh = false;
    var b: u8[>..] = [];
    http::qv_put(b, 0x0a);
    http::qv_put(b, id);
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
    var f: u8[>..] = [];
    frame(f, 0x04, "\x01");
    control("SETTINGS cut short", f);
    f.clear();
    frame(f, 0x04, "\x02\x00");
    control("SETTINGS with an HTTP/2 setting", f);
    f.clear();
    frame(f, 0x04, "\x21\x00\x01\x00");
    control("SETTINGS", f);
    f.clear();
    frame(f, 0x04, "\x01\x00\x06\x00\x01\x00");
    control("SETTINGS with QPACK_MAX_TABLE_CAPACITY twice", f);
    f.clear();
    frame(f, 0x04, "\x40\x40\x00\x21\x00\x40\x40\x01");
    control("SETTINGS with reserved 0x40 twice", f);
    f.clear();
    frame(f, 0x04, "\x40\x40\x00\x40\x5f\x00\x21\x00\x06\x00");
    control("SETTINGS with reserved 0x40, 0x5f, and 0x21", f);
    f.clear();
    frame(f, 0x0d, "\x05");
    frame(f, 0x0d, "\x03");
    control("MAX_PUSH_ID 5, then 3", f);
    f.clear();
    frame(f, 0x0d, "\x03");
    frame(f, 0x0d, "\x05");
    control("MAX_PUSH_ID 3, then 5", f);
    f.clear();
    frame(f, 0x07, "\x00");
    frame(f, 0x07, "\x04");
    control("GOAWAY 0, then 4", f);
    f.clear();
    frame(f, 0x07, "\x04");
    frame(f, 0x07, "\x00");
    control("GOAWAY 4, then 0", f);
    f.clear();
    frame(f, 0x0d, "\x05\x00");
    control("MAX_PUSH_ID with an octet more", f);
    f.clear();
    frame(f, 0x07, "");
    control("GOAWAY without its ID", f);
    // Only their types and lengths have come.
    for n in [65536, 65537] {
        f.clear();
        http::qv_put(f, 0x21);
        http::qv_put(f, n);
        control(str("a frame of ", n, " bytes"), f);
    }
    let most = 2 * http::Config { .. }.max_head + 1024;
    for n in [most, most + 1] {
        f.clear();
        http::qv_put(f, 0x01);
        http::qv_put(f, n);
        stream(str("HEADERS of ", n, " bytes"), 0, f);
    }
    for n in [128, 129] { stream(str("request stream ", n), 4 * (n - 1), ""); }
    for n in [8, 9] { stream(str("unidirectional stream ", n), 4 * (n - 1) + 2, ""); }
}
