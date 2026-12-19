// Heads that HTTP/1.1's parse would refuse, over h2 on serve and serve_epoll: a
// field name that isn't a token, in a head or in trailers, and a content-length
// above 0 on a request that ends with its head, also where the same block was
// kept from a request with a body; and a control byte other than tab in a value.
// Each resets its stream with PROTOCOL_ERROR
// (1), and the handler isn't called for it.
import std;
import http from "../../";
import http.hpack;
import http.h2frame;

// Answers with the request's fields and how long its body was.
fn handle(ev: http::Event, out: http::Reply) {
    http::whole(ev, out) { req, body, o =>
        var t: u8[>..] = [];
        format(t, body.len, " bytes");
        http::each_field(req) { name, value => format(t, ", ", name, "=", value); };
        http::respond(o, 200, "text/plain", t);
    };
}

thread_fn on_ring(cfg: http::Config) {
    let e = http::serve(cfg, false) { ev, st, out => handle(ev, out); };
    if e.code != 0 { http::report(e); }
}

thread_fn on_epoll(cfg: http::Config) {
    let e = http::serve_epoll(cfg, false) { ev, st, out => handle(ev, out); };
    if e.code != 0 { http::report(e); }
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

// A field as a literal that leaves the table alone (RFC 7541 §6.2.2), so that
// equal heads are equal blocks and the server can replay them.
fn literal(fb: u8[>..]&, name: const u8[:], value: const u8[:]) {
    assert(name.len < 127 && value.len < 127);
    fb.push(0);
    fb.push(name.len as u8);
    fb.append(name);
    fb.push(value.len as u8);
    fb.append(value);
}

// Stream id's HEADERS: a POST of / with one more field, if name isn't empty.
fn head(out: u8[>..]&, id: i64, name: const u8[:], value: const u8[:], end: bool) {
    var fb: u8[>..] = [];
    literal(fb, ":method", "POST");
    literal(fb, ":scheme", "http");
    literal(fb, ":path", "/");
    literal(fb, ":authority", "a");
    if name.len > 0 { literal(fb, name, value); }
    http::h2_write_headers(out, id, fb, end);
}

// Sends the frames on a connection of their own, and prints how each stream up
// to last ended.
fn run(port: i32, label: const u8[:], frames: const u8[:], last: i64 = 1) {
    var s = dial(port);
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { .. });
    out.append(frames);
    assert(http::send_all(s, out, 1000).code == 0);
    var got:  u8[>..]   = [];
    var buf:  u8[16384] = [0; 16384];
    var ends: u8[>..]   = [];
    var at = 0;
    var ended = 0;
    let want = (last + 1) / 2;
    while ended < want {
        let n = http::recv(s, buf, 5000);
        guard n > 0 else { break; }
        got.append(buf[..n]);
        loop {
            let f, size, err = http::h2_parse(got[at..], http::H2_MAX_FRAME_SIZE);
            guard size > 0 else { break; }
            at += size;
            guard f.stream > 0 else { continue; }
            if f.kind == http::H2_RST_STREAM {
                format(ends, "\n    ", f.stream, ": reset ", f.error);
                ended++;
            } else if f.kind == http::H2_DATA {
                format(ends, "\n    ", f.stream, ": ", f.data);
                if f.flags & http::H2_END_STREAM != 0 { ended++; }
            }
        }
    }
    http::hangup(s);
    print("  ", label, ":", ends, if ended < want { "\n    unfinished" } else { "" });
}

fn check(port: i32) {
    var f: u8[>..] = [];
    // Each delimiter (RFC 9110 §5.6.2) but ':', and a name HTTP/1.1 acts on.
    for c in "\"(),/;<=>?@[\\]{}" {
        f.clear();
        var name: u8[>..] = [];
        name.append("transfer-encoding");
        name.push(c);
        name.push('x');
        head(f, 1, name, "chunked", true);
        run(port, name, f);
    }
    for name in ["host(x", "content-length(x", "X", "x:y", "x!#$%&'*+-.^_`|~09az"] {
        var g: u8[>..] = [];
        head(g, 1, name, "1", true);
        run(port, name, g);
    }
    // Every control byte, at the start, the middle, and past the 16 bytes that
    // find_any takes at a time.
    var refused = 0;
    for c in 128 {
        guard c < 32 && c != '\t' || c == 127 else { continue; }
        for at in [0, 3, 20] {
            var v: u8[>..] = [];
            push_n(v, 'v', 24);
            v[at] = c as u8;
            assert(!http::h2_value_ok(v));
            refused++;
        }
    }
    print("  values refused: ", refused);
    for v in ["a\x01b", "a\x1b[31mb", "a\x7fb", "a\tb", "caf\xc3\xa9"] {
        var g: u8[>..] = [];
        head(g, 1, "x", v, true);
        var label: u8[>..] = [];
        label.append("a value with bytes");
        for c in v { format(label, " ", c as i64); }
        run(port, label, g);
    }
    f.clear();
    head(f, 1, "", "", false);
    http::h2_write_data(f, 1, "abc", false);
    var fb: u8[>..] = [];
    literal(fb, "x(y", "1");
    http::h2_write_headers(f, 1, fb, true);
    run(port, "x(y in trailers", f);

    f.clear();
    head(f, 1, "content-length", "5", true);
    run(port, "content-length 5, no body", f);
    f.clear();
    head(f, 1, "content-length", "0", true);
    run(port, "content-length 0, no body", f);
    // The third head is the last request's, the fifth an older one's.
    f.clear();
    for id in [1, 3] {
        head(f, id, "content-length", "3", false);
        http::h2_write_data(f, id, "abc", true);
    }
    head(f, 5, "content-length", "3", true);
    head(f, 7, "content-length", "0", true);
    head(f, 9, "content-length", "3", true);
    run(port, "a kept head, then without its body", f, 9);
}

fn main() {
    // Below the ephemeral ports (32768 up), where another test's client blocks the bind.
    let port = 20000 + (random_seed() % 9000) as i32;
    let w = [
        thread_spawn(on_ring, http::Config { address: "127.0.0.1", port: port, workers: 1, .. }),
        thread_spawn(on_epoll, http::Config { address: "127.0.0.1", port: port + 1, workers: 1, .. }),
    ];
    print("serve:");
    check(port);
    print("serve_epoll:");
    check(port + 1);
    http::stop();
    for t in w { thread_wait(t); }
}
