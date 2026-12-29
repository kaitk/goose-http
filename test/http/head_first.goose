// Config.head_first: REQUEST comes with the head, before a small body, so a
// handler refuses at once a client that names a body and stalls, chunked or
// not, before 100 Continue too, and one it lets in sends its body in pieces.
// On serve's ring, the emulated ring, and serve_epoll, over HTTP/1.1 and h2c.
// Without it the same requests get nothing until their body is there. After a
// refusal the handler gets none of the body, whether the client sends it with
// its next request or h2's window holds the refusal back. A loop
// whose handler takes whole requests alone stops with EINVAL, and so does one
// with max_trusted at max_conns.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;

struct St { whole: bool = false, n: i64 = 0, refused: bool = false }

// The worker's events that came after a refusal.
var late = 0;

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if st.refused {
        late++;
        return;
    }
    if ev.kind == http::REQUEST {
        st.whole = ev.whole;
        st.n = ev.data.len;
        if starts_with(ev.req.target, "/no") {
            st.refused = true;
            http::respond(out, 401, "text/plain", if ev.req.target == "/no" { "" } else { "refused" });
            return;
        }
        if ev.req.target == "/late" {
            http::respond(out, 200, "text/plain", str("whole, late ", late));
            return;
        }
    } else if ev.kind == http::BODY {
        st.n += ev.data.len;
    }
    if ev.kind == http::REQUEST && ev.whole || ev.kind == http::END { http::respond(out, 200, "text/plain", str(st.n, " whole ", st.whole)); }
}

let EPOLL = 0;
let RING = 1;
let EMULATED = 2;

thread_fn worker(cfg: http::Config, loop_kind: i64) {
    let e = if loop_kind == EPOLL {
        http::serve_epoll(cfg, St { .. }) { ev, st, out => handle(ev, st, out); }
    } else {
        var ring = cfg;
        ring.emulate_ring = loop_kind == EMULATED;
        http::serve(ring, St { .. }) { ev, st, out => handle(ev, st, out); }
    };
    http::exit_on_error(e);
}

fn dial(port: i32) -> http::Socket {
    for i in 500 {
        let s, e = http::connect("127.0.0.1", port, 1000);
        if e.code == 0 { return s; }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
}

// What comes on s until enough says so, for at most ms.
fn read<ENOUGH>(s: http::Socket, ms: i64) -> u8[>..] {
    var got: u8[>..]   = [];
    var buf: u8[16384] = [0; 16384];
    let until = http::net_clock_ms() + ms;
    while !ENOUGH(got) {
        let left = until - http::net_clock_ms();
        guard left > 0 else { break; }
        let n = http::recv(s, buf, left);
        guard n > 0 else { break; }
        got.append(buf[..n]);
    }
    return got;
}

// The status line, and the body after it, of what answers first, and of then,
// which goes once something came back or wait is over.
// With both, everything went first, and the second answer comes behind the first.
fn h1(port: i32, name: const u8[:], first: const u8[:], wait: i64 = 3000, then: const u8[:] = "", both: bool = false) {
    var s = dial(port);
    assert(http::send_all(s, first, 2000).code == 0);
    fn show(got: const u8[:]) {
        let eol = find(got, "\r\n");
        let end = find(got, "\r\n\r\n");
        print("  ", name, ": ", if eol > 0 { got[..eol] } else { "nothing" }, if end >= 0 && end + 4 < got.len { ", " } else { "" },
              if end >= 0 { got[end + 4..] } else { "" });
    }
    let one = read(s, wait) { got => if both { find(got, "whole") >= 0 } else { find(got, "\r\n\r\n") >= 0 } };
    if both {
        let end = find(one, "\r\n\r\n") + 4;
        show(one[..end]);
        show(one[end..]);
    } else { show(one); }
    if then.len > 0 {
        assert(http::send_all(s, then, 2000).code == 0);
        show(read(s, 3000) { got => find(got, "whole") >= 0 });
    }
    http::hangup(s);
}

// The :status of stream 1's response in got, but for 100, or 0.
fn h2_status(got: const u8[:]) -> i64 {
    var dec = http::hpack_table();
    var at = 0;
    var code = 0;
    loop {
        let f, size, err = http::h2_parse(got[at..], http::H2_MAX_FRAME_SIZE);
        guard size > 0 else { break; }
        at += size;
        if f.kind == http::H2_HEADERS && f.stream == 1 {
            var scratch: u8[>..] = [];
            http::hpack_decode(dec, f.data, scratch) { n, v =>
                if n == ":status" {
                    let k, ok = parse_int(v);
                    code = k;
                }
            };
        }
    }
    return code;
}

fn h2(port: i32, name: const u8[:], path: const u8[:], wait: i64, body: bool) {
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { .. });
    var enc = http::hpack_table();
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", "POST");
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", path);
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, 1, fb, false);
    if body { http::h2_write_data(out, 1, "hello", true); }
    var s = dial(port);
    assert(http::send_all(s, out, 2000).code == 0);
    print("  ", name, ": ", h2_status(read(s, wait) { got => h2_status(got) > 0 }));
    http::hangup(s);
}

// The DATA of stream id's in got, and whether it ended.
fn h2_body(got: const u8[:], id: i64) -> u8[>..], bool {
    var out: u8[>..] = [];
    var ended = false;
    var at = 0;
    loop {
        let f, size, err = http::h2_parse(got[at..], http::H2_MAX_FRAME_SIZE);
        guard size > 0 else { break; }
        at += size;
        if f.stream == id && f.kind == http::H2_DATA {
            out.append(f.data);
            ended = f.flags & http::H2_END_STREAM != 0;
        }
    }
    return out, ended;
}

fn h2_headers(out: u8[>..]&, enc: http::HpackTable&, id: i64, method: const u8[:], path: const u8[:], end: bool) {
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", method);
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", path);
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, id, fb, end);
}

// A client whose window takes none of a refusal sends the rest of its body, and
// a second request on another stream, and then opens the window.
fn h2_held(port: i32) {
    var piece: u8[>..] = [];
    piece.resize(10000, 'b');
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { initial_window_size: 0, .. });
    var enc = http::hpack_table();
    h2_headers(out, enc, 1, "POST", "/no/held", false);
    for i in 3 { http::h2_write_data(out, 1, piece, false); }
    var s = dial(port);
    assert(http::send_all(s, out, 2000).code == 0);
    var got = read(s, 3000) { got => h2_status(got) > 0 };
    let status = h2_status(got);
    let early, over = h2_body(got, 1);
    out.clear();
    http::h2_write_data(out, 1, piece, true);
    h2_headers(out, enc, 3, "GET", "/late", true);
    http::h2_write_window_update(out, 3, 100);
    assert(http::send_all(s, out, 2000).code == 0);
    fn whole(id: i64) -> u8[>..] {
        got.append(read(s, 3000) { more =>
            var all: u8[>..] = [];
            all.append(got);
            all.append(more);
            let text, ended = h2_body(all, id);
            ended
        });
        let text, ended = h2_body(got, id);
        return str(text, if ended { "" } else { " ..." });
    }
    print("  h2, a refusal its window holds: ", status, ", ", early.len, " bytes; another stream: ", whole(3));
    out.clear();
    http::h2_write_window_update(out, 1, 100);
    assert(http::send_all(s, out, 2000).code == 0);
    print("    once the window opens: ", whole(1));
    http::hangup(s);
}

fn run(port: i32, h2_port: i32, wait: i64, head_first: bool) {
    let post = "Host: x\r\nContent-Length: 5\r\n\r\n";
    h1(port, "refused before its body", str("POST /no HTTP/1.1\r\n", post), wait);
    h1(port, "chunked", "POST /no HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhe", wait);
    h1(port, "before 100 Continue", "POST /no HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 5\r\n\r\n", wait);
    h1(port, "let in", str("POST / HTTP/1.1\r\n", post, "he"), 200, "llo");
    h1(port, "chunked, let in", "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhe", 200, "llo\r\n0\r\n\r\n");
    h1(port, "let in after 100 Continue", "POST / HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 5\r\n\r\n", 3000, "hello");
    h1(port, "with its body", str("POST / HTTP/1.1\r\n", post, "hello"));
    h2(h2_port, "h2, refused before its body", "/no", wait, false);
    h2(h2_port, "h2, let in", "/", 3000, true);
    let next = "GET /late HTTP/1.1\r\nHost: x\r\n\r\n";
    if head_first {
        h1(port, "refused, then its body and another request", str("POST /no HTTP/1.1\r\n", post), wait, str("hello", next));
        h1(port, "chunked with trailers", "POST /no HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhe", wait,
           str("llo\r\n0\r\nX-Sum: 1\r\n\r\n", next));
    }
    h1(port, "all at once", str("POST /no HTTP/1.1\r\n", post, "hello", next), 3000, "", true);
    h2_held(h2_port);
}

fn main() {
    let port = check::ports(8);
    let kinds = check::loops();
    // Where a loop takes one listener, its port serves h2 too.
    let h2_at: i32 = if check::on_windows() { 0 } else { 4 };
    var cfg = http::Config { address: "127.0.0.1", port: port, workers: 1, head_first: true, body_ms: 20000, .. };
    if h2_at > 0 { cfg.listeners.push(http::Listener { port: port + 4, h2c: true }); }
    var ids: i64[>..] = [];
    for kind, i: i32 in kinds {
        cfg.port = port + i;
        if h2_at > 0 { cfg.listeners[0].port = port + h2_at + i; }
        ids.push(thread_spawn(worker, cfg, kind));
    }
    cfg.port = port + 3;
    if h2_at > 0 { cfg.listeners[0].port = port + h2_at + 3; }
    cfg.head_first = false;
    ids.push(thread_spawn(worker, cfg, kinds[0]));
    for kind, i: i32 in kinds {
        print(["serve_epoll", "serve", "serve, emulated"][kind]);
        run(port + i, port + h2_at + i, 3000, true);
    }
    print("without head_first");
    run(port + 3, port + h2_at + 3, 300, false);

    cfg.head_first = true;
    let whole = http::serve(cfg) { req, body, out => http::respond(out, 200, "text/plain", ""); };
    print("a handler of whole requests: ", whole.call, " ", whole.code == http::EINVAL);
    cfg.port = check::ports(1);
    cfg.listeners.clear();
    cfg.max_conns = 8;
    cfg.max_trusted = 8;
    let many = http::serve(cfg, St { .. }) { ev, st, out => handle(ev, st, out); };
    print("max_trusted at max_conns: ", many.call, " ", many.code == http::EINVAL);
    http::stop();
    for id in ids { thread_wait(id); }
}
