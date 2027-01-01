// A response that a handler pauses with later, and the client's reading, on
// both loops: one that takes none of what was sent is closed, at write_ms on
// HTTP/1.1 and idle_ms on h2, though TIMEOUT calls the handler meanwhile.
// Eight that read slowly, always behind, stay open, and so does a wait
// longer than write_ms with nothing unsent. An h2 stream that has waited past
// idle_ms when its client's window first holds its DATA has idle_ms from then.
// Windows lacks serve_epoll.
namespace paused_readers;

import std;
import http from "../../../";
import check from "../../";
import http.hpack;
import http.h2frame;

let WRITE_MS = 2000;
let IDLE_MS = 2500;
// When /late sends what its window holds. A sweep that gave that DATA no
// time of its own would end it within a second, and the test runs past that:
// EARLY_MS is between a second and idle_ms.
let LATE_MS = IDLE_MS + 500;
let EARLY_MS = 1750;
let RUN_MS = LATE_MS + 1800;
let SLOW = 8;
// More than a socket's buffers take, in pieces, and then a little each time.
let FILL = 16 << 20;
let PIECE = 65536;

enum Path { Other, Stalled, Slow, Quiet, Late }

struct St { path: Path = Path.Other, h2: bool = false, sent: i64 = 0, held: i64 = 0 }

// The worker's paused responses that ended with CLOSED, /late's where it came
// early.
var stalled = 0;
var stalled_h2 = 0;
var slow = 0;
var late = 0;

fn send(st: St&, out: http::Reply, n: i64) {
    var b: u8[>..] = [];
    b.resize(n, 'x');
    http::send(out, b);
    st.sent += n;
}

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST {
        let t = ev.req.target;
        if t == "/closed" {
            http::respond(out, 200, "text/plain",
                          str("stalled ", stalled, ", stalled on h2 ", stalled_h2, ", slow ", slow, ", late ", late));
            return;
        }
        st.h2 = t == "/stalled-h2";
        st.path = if starts_with(t, "/stalled") { Path.Stalled }
                  else if t == "/slow" { Path.Slow }
                  else if t == "/quiet" { Path.Quiet }
                  else { Path.Late };
        http::begin(out, 200, -1);
        send(st, out, 10);
        http::later(out, if st.path == Path.Quiet { WRITE_MS + 1500 } else if st.path == Path.Late { LATE_MS } else { 2 });
    } else if ev.kind == http::TIMEOUT {
        match st.path {
            Quiet => {
                http::end(out);
            },
            Late => {
                st.held = http::net_clock_ms();
                send(st, out, 10);
                http::later(out, 60000);
            },
            _ => {
                send(st, out, if st.sent < FILL && !st.h2 { PIECE } else { 100 });
                http::later(out, 2);
            },
        }
    } else if ev.kind == http::CLOSED {
        match st.path {
            Stalled => { if st.h2 { stalled_h2++; } else { stalled++; } },
            Slow => { slow++; },
            Late => { if st.held == 0 || http::net_clock_ms() - st.held < EARLY_MS { late++; } },
            _ => {},
        }
    }
}

thread_fn on_ring(cfg: http::Config) {
    http::exit_on_error(http::serve(cfg, St { .. }) { ev, st, out => handle(ev, st, out); });
}

thread_fn on_epoll(cfg: http::Config) {
    http::exit_on_error(http::serve_epoll(cfg, St { .. }) { ev, st, out => handle(ev, st, out); });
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

fn get(s: http::Socket, path: const u8[:]) {
    assert(http::send_all(s, str("GET ", path, " HTTP/1.1\r\nHost: x\r\n\r\n"), 1000).code == 0);
}

// A GET for path on h2's stream 1, whose window takes window bytes.
fn get_h2(s: http::Socket, path: const u8[:], window: i64) {
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { initial_window_size: window, .. });
    var enc = http::hpack_table();
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", "GET");
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", path);
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, 1, fb, true);
    assert(http::send_all(s, out, 1000).code == 0);
}

fn closed(port: i32) -> u8[>..] {
    var s = dial(port);
    get(s, "/closed");
    var buf: u8[4096] = [0; 4096];
    let n = http::recv(s, buf, 3000);
    http::hangup(s);
    assert(n > 0);
    return str(buf[find(buf, "\r\n\r\n") + 4..n]);
}

// The clients of the loop on port.
struct Clients { port: i32, stalled: http::Socket, stalled_h2: http::Socket, quiet: http::Socket, late: http::Socket,
                 slow: http::Socket[..SLOW], ended: bool = false }

fn open(port: i32) -> Clients {
    var slow: http::Socket[..SLOW] = [];
    for i in SLOW { slow.push(dial(port)); }
    return Clients { port: port, stalled: dial(port), stalled_h2: dial(port), quiet: dial(port), late: dial(port),
                     slow: slow };
}

fn ask(l: const Clients&) {
    for s in l.slow { get(s, "/slow"); }
    get(l.stalled, "/stalled");
    get_h2(l.stalled_h2, "/stalled-h2", 100);
    get(l.quiet, "/quiet");
    get_h2(l.late, "/late", 10);
}

thread_fn run(by: i64) {
    let port = check::ports(2);
    let cfg = http::Config { address: "127.0.0.1", port: port, workers: 1, write_ms: WRITE_MS, idle_ms: IDLE_MS,
                             mail_slots: 64, max_waiting: 64, .. };
    var other = cfg;
    other.port = port + 1;
    let a = thread_spawn(on_epoll, cfg);
    let b = thread_spawn(on_ring, other);
    let names = ["serve_epoll", "serve"];
    var loops: Clients[>..] = [];
    loops.push(open(port));
    loops.push(open(port + 1));
    var buf: u8[98304] = [0; 98304];
    // Once every client has connected, which can take long on a busy machine:
    // one that has asked must be read from in time.
    let start = http::net_clock_ms();
    for &l in loops { ask(l); }
    while http::net_clock_ms() - start < RUN_MS {
        sleep_ms(50);
        for &l in loops {
            for s in l.slow { http::recv(s, buf); }
            let n = http::recv(l.quiet, buf);
            if n >= 5 && buf[n - 5..n] == "0\r\n\r\n" { l.ended = true; }
        }
    }
    for &l, i in loops {
        check::say(str(names[i], ", closed: ", closed(l.port)[..], "; a long wait answered: ", l.ended));
        http::hangup(l.stalled);
        http::hangup(l.stalled_h2);
        http::hangup(l.quiet);
        http::hangup(l.late);
        for &s in l.slow { http::hangup(s); }
    }
    // The test stops both parts' loops.
    check::said(by);
    thread_wait(a);
    thread_wait(b);
}
