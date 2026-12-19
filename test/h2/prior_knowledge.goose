// h2c by prior knowledge on an HTTP/1.1 listener (RFC 9113 §3.3), on serve and
// serve_epoll: a connection that opens with HTTP/2's preface, in one read or
// split across two, is served over h2, while HTTP/1.1 on the same port is
// served as before; a bad request line gets 400, and a preface after a request,
// or a line that only starts as the preface does, gets HTTP/1.1's 505.
import std;
import http from "../../";
import http.hpack;
import http.h2frame;

fn handle(ev: http::Event, out: http::Reply) {
    http::whole(ev, out) { req, body, o => http::respond(o, 200, "text/plain", "hello"); };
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

// Sends the preface, its first split bytes apart from the rest when split > 0,
// then SETTINGS and a GET of /, and returns the response's :status and body.
fn h2c(port: i32, split: i64) -> u8[>..] {
    var s = dial(port);
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { .. });
    var enc = http::hpack_table();
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", "GET");
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", "/");
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, 1, fb, true);
    if split > 0 {
        assert(http::send_all(s, out[..split], 1000).code == 0);
        // Long enough for the server to read the first part on its own.
        sleep_ms(100);
    }
    assert(http::send_all(s, out[split..], 1000).code == 0);
    var got: u8[>..]   = [];
    var buf: u8[16384] = [0; 16384];
    var dec = http::hpack_table();
    var status: u8[>..] = [];
    var body:   u8[>..] = [];
    var at = 0;
    var ended = false;
    while !ended {
        let n = http::recv(s, buf, 5000);
        guard n > 0 else { break; }
        got.append(buf[..n]);
        loop {
            let f, size, err = http::h2_parse(got[at..], http::H2_MAX_FRAME_SIZE);
            guard size > 0 else { break; }
            at += size;
            guard f.stream == 1 else { continue; }
            if f.kind == http::H2_HEADERS {
                var scratch: u8[>..] = [];
                http::hpack_decode(dec, f.data, scratch) { name, v => if name == ":status" { status.append(v); } };
            } else if f.kind == http::H2_DATA {
                body.append(f.data);
            }
            if f.flags & http::H2_END_STREAM != 0 { ended = true; }
        }
    }
    http::hangup(s);
    var r: u8[>..] = [];
    format(r, if ended { "h2 " } else { "unfinished h2 " }, status, " ", body);
    return r;
}

// Sends request and returns the status line of each response the server
// sent before it closed, joined by " | ".
fn http1(port: i32, request: const u8[:]) -> u8[>..] {
    var s = dial(port);
    assert(http::send_all(s, request, 1000).code == 0);
    var got: u8[>..]   = [];
    var buf: u8[16384] = [0; 16384];
    loop {
        let n = http::recv(s, buf, 5000);
        guard n > 0 else { break; }
        got.append(buf[..n]);
    }
    http::hangup(s);
    var r: u8[>..] = [];
    var at = 0;
    loop {
        let k = find(got[at..], "HTTP/1.1 ");
        guard k >= 0 else { break; }
        let e = find(got[at + k..], "\r\n");
        guard e >= 0 else { break; }
        if r.len > 0 { r.append(" | "); }
        r.append(got[at + k..at + k + e]);
        at += k + e;
    }
    return r;
}

fn check(port: i32) {
    print("  the preface in one read: ", h2c(port, 0));
    print("  split after 3 bytes: ", h2c(port, 3));
    print("  split after the request line: ", h2c(port, 16));
    print("  split after the preface: ", h2c(port, http::H2_PREFACE.len));
    print("  HTTP/1.1: ", http1(port, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"));
    print("  a bad request line: ", http1(port, "GET /\r\nHost: x\r\n\r\n"));
    print("  the preface after a request: ", http1(port, str("GET / HTTP/1.1\r\nHost: x\r\n\r\n", http::H2_PREFACE)));
    print("  a line that starts as the preface: ", http1(port, "PRI * HTTP/2.0\r\n\r\nXX\r\n\r\n"));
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
