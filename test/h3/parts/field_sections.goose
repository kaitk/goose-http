// A request's field sections on HTTP/3: trailers are bound by max_head as
// the head is, which gets 431 past it, a :path past max_line 414, and a
// content-length past max_body 413. Its :method and :path follow
// HTTP/1.1's request line, a token and visible ASCII from '/'. A
// content-length is digits only, and :authority and Host are a Host field's
// value, as HTTP/1.1 takes them; an https request has one of the two. A
// malformed request's stream is reset with H3_MESSAGE_ERROR (0x10e), and a
// well-formed CONNECT gets 501, the handler not called for either. The
// last request section accepted is remembered, and the same bytes again take
// what was found in it where max_head still holds it; trailers never do.
namespace field_sections;

import std;
import http from "../../../";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.qpack;
import http.tls;
import http.h3;

// A HEADERS frame of the fields, names and values in turn.
fn headers(out: u8[>..]&, fields: const u8[:][:]) {
    var fb: u8[>..] = [];
    http::qpack_begin(fb);
    for i in fields.len / 2 { http::qpack_encode(fb, fields[2 * i], fields[2 * i + 1]); }
    http::qv_put(out, 0x01);
    http::qv_put(out, fb.len);
    out.append(fb);
}

var next_id: i64 = 0;

// A request of the frames, with FIN, on the next stream: what the handler
// got, and how the stream was answered; with fields, the fields it got.
fn request(label: const u8[:], frames: const u8[:], fields: bool = false,
           max_head: i64 = http::Config { .. }.max_head) {
    let ci = http::h3conns.alloc_index(http::H3Conn { live: true, .. });
    var q = http::H3ServerOf<bool> { .. };
    let cfg = http::Config { max_head: max_head, .. };
    let fresh = false;
    var b: u8[>..] = [];
    http::qv_put(b, 0x0b);
    http::qv_put(b, 0);
    http::qv_put(b, frames.len);
    b.append(frames);
    http::h3_frames(ci, 2, b, 0);
    var got: u8[>..] = [];
    var fs:  u8[>..] = [];
    http::h3_serve_conn(q, ci, cfg, fresh, "", 0) { ev, st, out =>
        if ev.kind == http::REQUEST {
            format(got, "REQUEST ", ev.req.method, " ", ev.req.target[..min(ev.req.target.len, 20)], ", trailers ", ev.trailers.len, " bytes");
            for c in ev.req.fields {
                if c == '\r' { fs.append("\\r"); }
                else if c == '\n' { fs.append("\\n"); }
                else { fs.push(c); }
            }
            http::respond(out, 204, "text/plain", "");
        }
    };
    let st .= http::h3strms[http::strm_find(http::h3conns[ci], 0)];
    if st.owe_reset {
        print(label, ": reset 0x", hex(st.reset_code));
        return;
    }
    // The response's HEADERS: a type, a length, and the field section.
    let sent = http::tx_bytes(st.tx, 0, st.tx.end);
    var r = http::QRd { at: 0, bad: false };
    http::qv(sent, r);
    let n = http::qv(sent, r);
    var huff: u8[>..] = [];
    http::qpack_decode(sent[r.at..r.at + n], huff) { name, value =>
        if name == ":status" { format(got, if got.len > 0 { ", " } else { "" }, "status ", value); }
    };
    print(label, ": ", got);
    if fields { print("  fields: ", fs); }
}

fn hex(v: i64) -> u8[>..] {
    var out: u8[>..] = [];
    format_int(out, v, 16, 0, '0');
    return out;
}

thread_fn run() {
    var big: u8[>..] = [];
    push_n(big, 'v', 9000);
    var f: u8[>..] = [];
    let get = [":method", "GET", ":scheme", "https", ":path", "/a", ":authority", "x"];
    headers(f, get);
    headers(f, ["x-t", "small"]);
    request("small trailers", f);
    f.clear();
    headers(f, get);
    headers(f, ["x-t", big]);
    request("trailers past max_head", f);
    f.clear();
    headers(f, [":method", "GET", ":scheme", "https", ":path", "/a", ":authority", "x", "x-h", big]);
    request("a head past max_head", f);
    let cfg = http::Config { .. };
    for over in 2 {
        var target: u8[>..] = ['/'];
        push_n(target, 'p', cfg.max_line - 1 + over);
        var g: u8[>..] = [];
        headers(g, [":method", "GET", ":scheme", "https", ":path", target, ":authority", "x"]);
        request(str("a :path of max_line and ", over), g, false, 4 * cfg.max_line);
        g.clear();
        headers(g, [":method", "POST", ":scheme", "https", ":path", "/a", ":authority", "x", "content-length", str(cfg.max_body + over)]);
        http::qv_put(g, 0x00);
        http::qv_put(g, 20000);
        push_n(g, 'b', 20000);
        request(str("a content-length of max_body and ", over), g);
    }
    let paths = ["/a\x1b[31mb", "an escape character", "/a b", "a space", "/a\xffb", "a byte past ASCII", "a",
                 "no '/' first", "/a%zz", "a broken escape", "*", "* for GET"];
    for i in paths.len / 2 {
        var g: u8[>..] = [];
        headers(g, [":method", "GET", ":scheme", "https", ":path", paths[2 * i], ":authority", "x"]);
        request(str(":path with ", paths[2 * i + 1]), g);
    }
    let methods = ["G\x1b[2JET", "an escape character", "GE T", "a space", "", "nothing"];
    for i in methods.len / 2 {
        var g: u8[>..] = [];
        headers(g, [":method", methods[2 * i], ":scheme", "https", ":path", "/a", ":authority", "x"]);
        request(str(":method with ", methods[2 * i + 1]), g);
    }
    f.clear();
    headers(f, [":method", "OPTIONS", ":scheme", "https", ":path", "*", ":authority", "x"]);
    request("OPTIONS *", f);
    for v in ["0", "+0", "-0"] {
        var g: u8[>..] = [];
        headers(g, [":method", "GET", ":scheme", "https", ":path", "/a", ":authority", "x", "content-length", v]);
        request(str("content-length ", v), g);
    }
    for v in ["x:443", "u@x", "x/y"] {
        var g: u8[>..] = [];
        headers(g, [":method", "GET", ":scheme", "https", ":path", "/a", ":authority", v]);
        request(str(":authority ", v), g);
        g.clear();
        headers(g, [":method", "GET", ":scheme", "https", ":path", "/a", "host", v]);
        request(str("host ", v), g);
    }
    for name in ["transfer-encoding(x", "host/x", "x\"y", "x!#$%&'*+-.^_`|~09az"] {
        var g: u8[>..] = [];
        headers(g, [":method", "GET", ":scheme", "https", ":path", "/a", ":authority", "x", name, "1"]);
        request(str("a field named ", name), g);
    }
    for v in ["a\x01b", "a\x1bb", "a\x7fb", "a\tb", "a\xffb"] {
        var g: u8[>..] = [];
        headers(g, [":method", "GET", ":scheme", "https", ":path", "/a", ":authority", "x", "x", v]);
        request(str("a value with byte ", v[1] as i64), g);
    }
    f.clear();
    headers(f, get);
    headers(f, ["x(y", "1"]);
    request("trailers with a field named x(y", f);
    // The same section with a body, which leaves it in the memo, and without.
    f.clear();
    headers(f, [":method", "POST", ":scheme", "https", ":path", "/a", ":authority", "x", "content-length", "3"]);
    request("content-length 3, no body", f);
    var body: u8[>..] = [];
    body.append(f);
    http::qv_put(body, 0x00);
    http::qv_put(body, 3);
    body.append("abc");
    request("content-length 3 and 3 bytes", body);
    request("  again, no body", f);
    f.clear();
    headers(f, [":method", "GET", ":scheme", "https", ":path", "/a"]);
    request("neither :authority nor Host", f);
    let hosts = ["x", "X", "y", "x:443"];
    for v in hosts {
        var g: u8[>..] = [];
        headers(g, [":method", "GET", ":scheme", "https", ":path", "/a", ":authority", "x", "host", v]);
        request(str(":authority x and host ", v), g);
        request("  again", g);
    }
    f.clear();
    headers(f, [":method", "GET", ":scheme", "https", ":path", "/a", "host", "x", "host", "x"]);
    request("two hosts", f);
    request("  again", f);

    f.clear();
    headers(f, [":method", "CONNECT", ":authority", "x:443"]);
    request("CONNECT", f);
    request("  again", f);
    body.clear();
    body.append(f);
    http::qv_put(body, 0x00);
    http::qv_put(body, 3);
    body.append("abc");
    request("  with 3 bytes", body);
    let connects = [":path", "/", ":scheme", "https"];
    for i in connects.len / 2 {
        var g: u8[>..] = [];
        headers(g, [":method", "CONNECT", ":authority", "x:443", connects[2 * i], connects[2 * i + 1]]);
        request(str("CONNECT with a ", connects[2 * i]), g);
        request("  again", g);
    }
    f.clear();
    headers(f, [":method", "CONNECT"]);
    request("CONNECT without :authority", f);
    f.clear();
    headers(f, get);
    request("GET after CONNECT", f);

    // The last request section decoded is remembered. Its fields are marked
    // in the memo, which only a reuse gives back.
    f.clear();
    headers(f, [":method", "GET", ":scheme", "https", ":path", "/m", ":authority", "x", "cookie", "a=1",
                "content-length", "0"]);
    request("a section to remember", f, true);
    http::h3fields_memo.fields.clear();
    http::h3fields_memo.fields.append("x-marked: 1\r\n");
    request("the same section", f, true);
    var g: u8[>..] = [];
    headers(g, [":method", "GET", ":scheme", "https", ":path", "/n", ":authority", "x", "cookie", "a=1",
                "content-length", "0"]);
    assert(g.len == f.len);
    request("one as long that differs", g, true);
    http::h3fields_memo.fields.clear();
    http::h3fields_memo.fields.append("x-marked: 1\r\n");
    // Its fields take 256 bytes of max_head.
    request("the same under a max_head of 256", g, true, 256);
    request("the same under a max_head of 255", g, false, 255);
    g.clear();
    headers(g, [":method", "GET", ":scheme", "https", ":path", "/a", ":authority", "x"]);
    request("a section to remember", g);
    var t: u8[>..] = [];
    t.append(g);
    t.append(g);
    request("trailers the same as the memo's head", t);
}
