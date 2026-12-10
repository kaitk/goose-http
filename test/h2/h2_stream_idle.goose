// An h2c connection's deadline is idle_ms from a stream's last move, on each
// loop: a stalled upload, a response a window of 0 holds, and a header block
// trickled a byte per CONTINUATION each end there though the client sends a
// frame every 100 ms, while a stream whose body keeps coming stays open. The
// stalled upload's gathered body holds most of the worker's gather budget,
// so another upload gets 503 meanwhile, and 200 once the close gives the
// budget back.
import std;
import http from "../../";
import http.hpack;
import http.h2frame;

let IDLE_MS = 1000;
let BUDGET = 200000;

struct St { g: http::Gather = http::Gather { .. }, count: bool = false }

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST { st.count = ev.req.target == "/count"; }
    if st.count {
        if ev.kind == http::END { http::respond(out, 200, "text/plain", "counted"); }
        return;
    }
    if ev.kind == http::REQUEST && ev.req.target == "/big" {
        var body: u8[>..] = [];
        body.resize(100000, 'b');
        http::respond(out, 200, "text/plain", body);
        return;
    }
    http::gather(ev, st.g, out, 1 << 20) { req, body, o => http::respond(o, 200, "text/plain", str(body.len)); };
}

fn config(port: i32) -> http::Config {
    return http::Config { address: "127.0.0.1", port: port, workers: 1, h2c: true, idle_ms: IDLE_MS, .. };
}

thread_fn on_epoll(cfg: http::Config) {
    http::gather_budget(BUDGET);
    let e = http::serve_epoll(cfg, St { .. }) { ev, st, out => handle(ev, st, out); };
    if e.code != 0 { http::report(e); }
}

thread_fn on_ring(cfg: http::Config) {
    http::gather_budget(BUDGET);
    let e = http::serve(cfg, St { .. }) { ev, st, out => handle(ev, st, out); };
    if e.code != 0 { http::report(e); }
}

let STALL = 0;
let ZERO_WINDOW = 1;
let TRICKLE = 2;
let MOVING = 3;
let PROBE = 4;

// A connection, and the first of what the server sent it.
struct Client { s: http::Socket, kind: i64, closed: bool = false, got: u8[..4096] = [] }

fn dial(port: i32) -> http::Socket {
    for i in 500 {
        let s, e = http::connect("127.0.0.1", port, 1000);
        if e.code == 0 { return s; }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
}

// The HEADERS of a connection's one request, stream 1.
fn request(method: const u8[:], path: const u8[:], length: i64, end: bool, out: u8[>..]&) {
    var enc = http::hpack_table();
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", method);
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", path);
    http::hpack_encode(enc, fb, ":authority", "localhost");
    if length >= 0 { http::hpack_encode(enc, fb, "content-length", str(length)); }
    http::h2_write_headers(out, 1, fb, end);
}

fn body(out: u8[>..]&, n: i64, end: bool) {
    var b: u8[>..] = [];
    b.resize(n, 'x');
    var at = 0;
    while at < n {
        let k = min(n - at, 16384);
        http::h2_write_data(out, 1, b[at..at + k], end && at + k == n);
        at += k;
    }
}

// Opens a connection for kind, and sends its first frames.
fn open(port: i32, kind: i64) -> Client {
    var c = Client { s: dial(port), kind: kind };
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { initial_window_size: if kind == ZERO_WINDOW { 0 } else { 65535 }, .. });
    if kind == STALL {
        request("POST", "/up", 150000, false, out);
        body(out, 9000, false);
    } else if kind == ZERO_WINDOW {
        request("GET", "/big", -1, true, out);
    } else if kind == TRICKLE {
        http::h2_head(out, 1, http::H2_HEADERS, 0, 1);
        out.push(0x82);
    } else if kind == MOVING {
        request("POST", "/count", 100000, false, out);
    } else if kind == PROBE {
        request("POST", "/up", 60000, false, out);
        body(out, 9000, false);
    }
    assert(http::send_all(c.s, out, 1000).code == 0);
    return c;
}

// The frame each kind sends every 100 ms.
fn tick(c: Client&) {
    var out: u8[>..] = [];
    if c.kind == TRICKLE {
        http::h2_head(out, 1, http::H2_CONTINUATION, 0, 1);
        out.push(0x82);
    } else if c.kind == MOVING {
        http::h2_write_data(out, 1, "0123456789", false);
    } else if c.kind != PROBE {
        http::h2_write_ping(out, "12345678", false);
    }
    if out.len > 0 && http::send(c.s, out) < 0 { c.closed = true; }
}

// What the server sent since the last call, until it closes.
fn drain(c: Client&) {
    var buf: u8[16384] = [0; 16384];
    while !c.closed {
        let n = http::recv(c.s, buf);
        if n == -http::EAGAIN { return; }
        if n == -http::EINTR { continue; }
        if n <= 0 {
            c.closed = true;
            return;
        }
        let k = min(n, c.got.cap - c.got.len);
        for b in buf[..k] { c.got.push(b); }
    }
}

// The :status of stream 1's response in what c got, or 0.
fn status(c: Client&) -> i64 {
    var dec = http::hpack_table();
    var at = 0;
    var code = 0;
    loop {
        let f, size, err = http::h2_parse(c.got[at..], http::H2_MAX_FRAME_SIZE);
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

// A whole upload of n bytes, on a connection of its own: its status.
fn upload(port: i32, n: i64) -> i64 {
    var c = Client { s: dial(port), kind: PROBE };
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { .. });
    request("POST", "/up", n, false, out);
    body(out, n, true);
    assert(http::send_all(c.s, out, 2000).code == 0);
    let until = http::net_clock_ms() + 2000;
    while status(c) == 0 && !c.closed && http::net_clock_ms() < until {
        sleep_ms(10);
        drain(c);
    }
    http::hangup(c.s);
    return status(c);
}

fn main() {
    let port = 20000 + (random_seed() % 20000) as i32;
    let loops = ["epoll", "uring"];
    let ports = [port, port + 1];
    let w1 = thread_spawn(on_epoll, config(ports[0]));
    let w2 = thread_spawn(on_ring, config(ports[1]));
    var clients: Client[>..] = [];
    for p in ports {
        for kind in [STALL, ZERO_WINDOW, TRICKLE, MOVING] { clients.push(open(p, kind)); }
    }
    // Four times idle_ms, for the sweep each second, and a loaded machine.
    let start = http::net_clock_ms();
    var probed = false;
    while http::net_clock_ms() - start < 4 * IDLE_MS {
        sleep_ms(100);
        if !probed && http::net_clock_ms() - start >= 300 {
            for p in ports { clients.push(open(p, PROBE)); }
            probed = true;
        }
        for &c in clients {
            drain(c);
            if !c.closed { tick(c); }
        }
    }
    let names = ["a stalled upload", "a response a window of 0 holds", "a header block trickled", "a moving upload",
                 "an upload while the stalled one holds the budget"];
    // Each loop's four, then the probes, epoll's first.
    for j in 2 {
        print(loops[j], ":");
        for i in 4 {
            let c .= clients[4 * j + i];
            print("  ", names[c.kind], ": ", if c.closed { "closed" } else { "open" });
        }
        print("  ", names[PROBE], ": ", status(clients[8 + j]));
        print("  an upload once the stalled one closed: ", upload(ports[j], 60000));
    }
    for &c in clients { http::hangup(c.s); }
    http::stop();
    thread_wait(w1);
    thread_wait(w2);
}
