// WebSocket's unmasking and UTF-8 check (websocket.goose) over many payload
// lengths, mask keys, and alignments, through an echo handler: each case's
// echo is compared with what was sent, and a summary is printed.
import std;
import http from "../../";
import hash from "github.com/kaitk/goose-hash@v0.0.10";
import http.websocket;
import check from "../";

let UPGRADE = "GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n";

struct St { ws: http::WebSocket = http::WebSocket { limit: 1 << 20, .. } }

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST {
        http::ws_upgrade(ev.req, st.ws, out);
    } else {
        http::ws_read(ev, st.ws, out) { op, data, o => http::ws_send(o, op, data); };
    }
}

// Appends a masked client frame with the given key.
fn frame(out: u8[>..]&, fin: bool, op: u8, payload: const u8[:], key: const u8[:]) {
    out.push((if fin { 0x80 } else { 0 }) | op);
    let n = payload.len;
    if n < 126 {
        out.push(0x80 | n as! u8);
    } else if n < 65536 {
        out.push(0x80 | 126);
        out.push((n >> 8) as! u8);
        out.push(n as! u8);
    } else {
        out.push(0x80 | 127);
        for i in 8 { out.push((n >> (56 - 8 * i)) as! u8); }
    }
    out.append(key);
    for b, i in payload { out.push(b ^ key[i & 3]); }
}

// Upgrades a connection, hands it data in one read, and returns what the
// server sent after its 101.
fn talk(data: const u8[:]) -> u8[>..] {
    var buf: u8[>..] = [];
    buf.append(UPGRADE);
    let r, s = http::parse(buf);
    assert(s == 200);
    var stream = http::Stream { .. };
    var st = St { .. };
    var out: u8[>..] = [];
    let reply = http::Reply { buf: out, common: check::COMMON, keep_alive: r.keep_alive, minor: r.minor, head: false,
                              stream: stream };
    handle(http::Event { kind: http::REQUEST, req: r, data: "", whole: true, trailers: "" }, st, reply);
    let mark = out.len;
    handle(http::Event { kind: http::BODY, req: r, data: data, whole: false, trailers: "" }, st, reply);
    handle(http::Event { kind: http::CLOSED, req: r, data: "", whole: false, trailers: "" }, st, reply);
    var t: u8[>..] = [];
    t.append(out[mark..]);
    return t;
}

// The frame at out[at..]: its payload's start and length, and its opcode.
fn parts(out: const u8[:], at: i64) -> i64, i64, u8 {
    let s = out[at..];
    var n = (s[1] & 0x7F) as i64;
    var h = 2;
    if n == 126 {
        n = (s[2] as i64) << 8 | s[3];
        h = 4;
    } else if n == 127 {
        n = 0;
        for i in 8 { n = n << 8 | s[2 + i]; }
        h = 10;
    }
    return at + h, n, s[0] & 0x0F;
}

fn bytes_of(n: i64, seed: i64) -> u8[>..] {
    var p: u8[>..] = [];
    for i in n { p.push(((i * 37 + seed * 11 + (i >> 3) * 5) & 0xFF) as! u8); }
    return p;
}

// Whether the echo of one frame holds op and payload.
fn echoed(out: const u8[:], op: u8, payload: const u8[:], at: i64 = 0) -> bool {
    guard out.len > at + 1 else { return false; }
    let start, n, o = parts(out, at);
    return o == op && n == payload.len && start + n == out.len && equal(out[start..start + n], payload);
}

fn equal(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len == b.len else { return false; }
    for x, i in a { if x != b[i] { return false; } }
    return true;
}

fn close_code(out: const u8[:]) -> i64 {
    guard out.len >= 4 && out[0] == 0x88 else { return -1; }
    return (out[2] as i64) << 8 | out[3];
}

// A character of 2, 3, or 4 bytes.
fn character(c: i64) -> u8[>..] {
    var p: u8[>..] = [];
    if c == 0 { p.append([0xC3, 0xA9]); }
    else if c == 1 { p.append([0xE2, 0x82, 0xAC]); }
    else { p.append([0xF0, 0x9F, 0x98, 0x80]); }
    return p;
}

// Bytes that are not UTF-8 after ASCII: a lead byte, a truncated character,
// an overlong form, a surrogate, a stray continuation byte.
fn invalid(c: i64) -> u8[>..] {
    var p: u8[>..] = [];
    if c == 0 { p.append([0xFF]); }
    else if c == 1 { p.append([0xC3]); }
    else if c == 2 { p.append([0xC0, 0xAF]); }
    else if c == 3 { p.append([0xE2, 0x82]); }
    else if c == 4 { p.append([0xED, 0xA0, 0x80]); }
    else { p.append([0x80]); }
    return p;
}

fn main() {
    let keys:  u8[4][4] = [[0x12, 0x34, 0x56, 0x78], [0xFF, 0x00, 0x80, 0x01], [0, 0, 0, 0], [0xA5, 0x5A, 0xC3, 0x3C]];
    let sizes: i64[8]   = [125, 126, 127, 255, 1000, 4099, 65535, 70001];

    // Every length from 0 to 40 and some long ones, with each key, each
    // start of the frame in the read (a ping of 0-9 bytes before it moves it),
    // as one binary message.
    var cases = 0;
    var bad = 0;
    for k in 4 {
        for lead in 10 {
            for n in 48 {
                let len = if n < 41 { n } else { sizes[n - 41 + (k & 1)] };
                let p = bytes_of(len, k + lead);
                var b: u8[>..] = [];
                frame(b, true, 9, bytes_of(lead, 3), keys[(k + 1) & 3]);
                frame(b, true, http::WS_BINARY, p, keys[k]);
                let out = talk(b);
                let _, m, _ = parts(out, 0);
                cases++;
                if m != lead || !echoed(out, 2, p, lead + 2) { bad++; }
            }
        }
    }
    print("binary, ", cases, " cases, ", bad, " wrong");

    // The same message in two fragments, the second unmasked from its own start.
    cases = 0;
    bad = 0;
    for n in 80 {
        for cut in [0, 1, 3, 7, 8, 9, 33] {
            guard cut <= n else { continue; }
            let p = bytes_of(n, 5);
            var b: u8[>..] = [];
            frame(b, false, http::WS_BINARY, p[..cut], keys[1]);
            frame(b, true, 0, p[cut..], keys[3]);
            cases++;
            if !echoed(talk(b), 2, p) { bad++; }
        }
    }
    print("fragments, ", cases, " cases, ", bad, " wrong");

    // Text: ASCII alone, and with a two, three, or four-byte character at every
    // position of a string of up to 40 bytes.
    cases = 0;
    bad = 0;
    for len in 70 {
        var p: u8[>..] = [];
        for i in len { p.push('a' + (i % 26) as! u8); }
        var b: u8[>..] = [];
        frame(b, true, http::WS_TEXT, p, keys[0]);
        cases++;
        if !echoed(talk(b), 1, p) { bad++; }
    }
    for c in 3 {
        for len in 41 {
            for at in len {
                var p: u8[>..] = [];
                for i in at { p.push('a' + (i % 26) as! u8); }
                p.append(character(c));
                for i in len - at { p.push('b'); }
                var b: u8[>..] = [];
                frame(b, true, http::WS_TEXT, p, keys[c]);
                cases++;
                if !echoed(talk(b), 1, p) { bad++; }
            }
        }
    }
    print("text, valid, ", cases, " cases, ", bad, " wrong");

    // Bad bytes after an ASCII run: each fails with 1007.
    cases = 0;
    bad = 0;
    for c in 6 {
        for len in 70 {
            var p: u8[>..] = [];
            for i in len { p.push('a'); }
            p.append(invalid(c));
            var b: u8[>..] = [];
            frame(b, true, http::WS_TEXT, p, keys[1]);
            cases++;
            if close_code(talk(b)) != 1007 { bad++; }
        }
    }
    print("text, invalid, ", cases, " cases, ", bad, " wrong");

    // A character split across fragments, after an ASCII run of 0-39 bytes.
    cases = 0;
    bad = 0;
    for len in 40 {
        var p: u8[>..] = [];
        for i in len { p.push('a'); }
        let euro = character(1);
        for cut in 2 {
            var b:     u8[>..] = [];
            var first: u8[>..] = [];
            first.append(p);
            first.append(euro[..cut + 1]);
            frame(b, false, http::WS_TEXT, first, keys[2]);
            frame(b, true, 0, euro[cut + 1..], keys[3]);
            var whole: u8[>..] = [];
            whole.append(p);
            whole.append(euro);
            cases++;
            if !echoed(talk(b), 1, whole) { bad++; }
            // The same cut, with a wrong continuation byte, fails.
            var c: u8[>..] = [];
            frame(c, false, http::WS_TEXT, first, keys[2]);
            frame(c, true, 0, [0x41], keys[3]);
            cases++;
            if close_code(talk(c)) != 1007 { bad++; }
        }
    }
    print("text, fragments, ", cases, " cases, ", bad, " wrong");
}
