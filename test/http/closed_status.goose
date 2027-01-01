// CLOSED's status: that of the refusal the loop wrote in the handler's place
// for the exchange, or 0 when it wrote none, on serve's ring (io_uring where
// there is one), the emulated ring, and serve_epoll, over HTTP/1.1 and h2c:
// a chunk over max_body (413), a chunk that isn't one (400), a body that
// stops coming (408), and a client that leaves mid-body (0), after a 201 on
// the same connection or a response begun at REQUEST too; on h2, DATA
// past max_body (413), a dropped body the handler doesn't answer (500), and
// a client that leaves (0).
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;

struct St { n: i64 = 0 }

// The statuses of the worker's CLOSEDs since the last /log.
var log: u8[..4096] = [];
var logged = 0;

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::CLOSED {
        format(log, "  CLOSED ", ev.status, "\n");
    } else if ev.kind == http::REQUEST && ev.req.target == "/drop" {
        http::drop_input(out);
    } else if ev.kind == http::REQUEST && ev.req.target == "/log" {
        http::respond(out, 200, "text/plain", log[logged..]);
        logged = log.len;
    } else if ev.kind == http::REQUEST && ev.req.target == "/ok" {
        http::respond(out, 201, "text/plain", "ok");
    } else if ev.kind == http::REQUEST && ev.req.target == "/stream" {
        http::begin(out, 202, -1);
        http::send(out, "x");
    }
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

// What the server sends on s within ms, until it closes or that ends.
fn read_for(s: http::Socket, ms: i64) -> u8[>..] {
    var got: u8[>..]   = [];
    var buf: u8[16384] = [0; 16384];
    let until = http::net_clock_ms() + ms;
    while http::net_clock_ms() < until {
        let n = http::recv(s, buf);
        if n == -http::EAGAIN || n == -http::EINTR {
            sleep_ms(10);
            continue;
        }
        guard n > 0 else { break; }
        got.append(buf[..n]);
    }
    return got;
}

// Says which CLOSEDs the loop on port had since the last call, once it has had
// time to see a close, and to call the handler twice.
fn closes(port: i32) {
    sleep_ms(200);
    var s = dial(port);
    assert(http::send_all(s, "GET /log HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 2000).code == 0);
    let got = read_for(s, 5000);
    http::hangup(s);
    let text = got[find(got, "\r\n\r\n") + 4..];
    check::say(if text.len > 0 { text[..text.len - 1] } else { "  no CLOSED" });
}

// Sends data on a connection of its own, says the status line of what
// comes back within ms, or that nothing did, and closes; then says what
// the handler's CLOSED said.
fn h1(port: i32, name: const u8[:], data: const u8[:], ms: i64) {
    check::say(str(name));
    var s = dial(port);
    assert(http::send_all(s, data, 2000).code == 0);
    let got = read_for(s, ms);
    let eol = find(got, "\r\n");
    check::say(str("  ", if eol > 0 { got[..eol] } else { "nothing" }));
    http::hangup(s);
    closes(port);
}

fn filler(n: i64) -> u8[>..] {
    var b: u8[>..] = [];
    b.resize(n, 'x');
    return b;
}

// Stream 1's HEADERS, without END_STREAM.
fn h2_post(path: const u8[:], out: u8[>..]&) {
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { .. });
    var enc = http::hpack_table();
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", "POST");
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", path);
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, 1, fb, false);
}

fn h2_data(out: u8[>..]&, n: i64) {
    let b = filler(16384);
    var at = 0;
    while at < n {
        let k = min(n - at, 16384);
        http::h2_write_data(out, 1, b[..k], false);
        at += k;
    }
}

// The :status of stream 1's response in got, or 0.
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

// Sends first, then, after the server has had it, then; says stream 1's
// status, and closes, as h1 does. HTTP/1.1 is on h1_port.
fn h2(port: i32, h1_port: i32, name: const u8[:], first: const u8[:], then: const u8[:]) {
    check::say(str(name));
    var s = dial(port);
    assert(http::send_all(s, first, 2000).code == 0);
    sleep_ms(100);
    if then.len > 0 { assert(http::send_all(s, then, 2000).code == 0); }
    let got = read_for(s, 300);
    check::say(str("  :status ", h2_status(got)));
    http::hangup(s);
    closes(h1_port);
}

// Starts a loop that serves HTTP/1.1 on port and h2c on h2_port.
fn start(loop_kind: i64, port: i32, h2_port: i32) -> i64 {
    // max_body over the h2 gather's and the read buffer's 16 KiB, so that
    // the handler has the request before the refusal.
    var cfg = http::Config { address: "127.0.0.1", port: port, workers: 1, max_body: 40000, body_ms: 1000, .. };
    cfg.listeners.push(http::Listener { port: h2_port, h2c: true });
    return thread_spawn(worker, cfg, loop_kind);
}

thread_fn run(by: i64, port: i32, h2_port: i32) {
    var big: u8[>..] = [];
    big.append("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n10000\r\n");
    big.append(filler(100));
    h1(port, "a chunk over max_body", big, 2000);

    var bad: u8[>..] = [];
    bad.append("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n8000\r\n");
    bad.append(filler(0x8000));
    bad.append("\r\nzz\r\n");
    h1(port, "a chunk size that isn't hex", bad, 2000);

    var slow: u8[>..] = [];
    slow.append("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 30000\r\n\r\n");
    slow.append(filler(10));
    h1(port, "a body that stops coming", slow, 4000);
    h1(port, "a client that leaves mid-body", slow, 300);

    // The handler's own status, of this request or the one before on the
    // connection, isn't a refusal.
    var after: u8[>..] = [];
    after.append("GET /ok HTTP/1.1\r\nHost: x\r\n\r\nPOST / HTTP/1.1\r\nHost: x\r\nContent-Length: 30000\r\n\r\n");
    after.append(filler(10));
    h1(port, "a 201, then a client that leaves mid-body", after, 300);
    var streaming: u8[>..] = [];
    streaming.append("POST /stream HTTP/1.1\r\nHost: x\r\nContent-Length: 30000\r\n\r\n");
    streaming.append(filler(10));
    h1(port, "a response begun, then a client that leaves mid-body", streaming, 300);

    var head: u8[>..] = [];
    h2_post("/", head);
    h2_data(head, 20000);
    var more: u8[>..] = [];
    h2_data(more, 30000);
    h2(h2_port, port, "h2: DATA past max_body", head, more);

    var drop: u8[>..] = [];
    h2_post("/drop", drop);
    h2_data(drop, 20000);
    h2(h2_port, port, "h2: a dropped body, not answered", drop, "");

    h2(h2_port, port, "h2: a client that leaves mid-body", head, "");
    check::said(by);
}

fn main() {
    let port = check::ports(6);
    let kinds = [EPOLL, RING, EMULATED];
    var w: i64[>..] = [];
    for kind, i: i32 in kinds { w.push(start(kind, port + i, port + 3 + i)); }
    // Each loop's clients on a thread of their own.
    for kind, i: i32 in kinds { w.push(thread_spawn(run, kind, port + i, port + 3 + i)); }
    check::print_said(["serve_epoll", "serve", "serve, emulated"]);
    http::stop();
    for t in w { thread_wait(t); }
}
