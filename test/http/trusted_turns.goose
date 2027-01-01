// Config.max_trusted's order over connections that are used again, on
// serve_epoll, serve's ring, and the emulated ring, each with 4 places:
//
// - One that holds part of its next request, a head or a small body, is busy,
//   and an older busy one goes before it. The same on h2, with part of a frame.
// - One whose answer was still going out at the last look for a place goes
//   first once the answer is out.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;

extern fn test_unbuffered(fd: i32) -> i32;

let HALF = "GET / HTTP/1.1\r\nHo";
let BIG: i64 = 32 << 20;

fn handle(ev: http::Event, out: http::Reply) {
    guard ev.kind == http::REQUEST else { return; }
    if ev.req.target == "/known" { http::respond(out, 200, "text/plain", str("marked ", out.trust())); }
    else if ev.req.target == "/big" {
        var b: u8[>..] = [];
        b.resize(BIG, 'b');
        assert(test_unbuffered(out.fd) == 0);
        http::respond(out, 200, "text/plain", b);
    } else { http::respond(out, 200, "text/plain", "answered"); }
}

let EPOLL = 0;
let RING = 1;
let EMULATED = 2;

thread_fn worker(cfg: http::Config, loop_kind: i64) {
    // Rarely, so that the slow reader's answer is out between two looks.
    http::guest_look_ms = 1000;
    let e = if loop_kind == EPOLL {
        http::serve_epoll(cfg, false) { ev, st, out => handle(ev, out); }
    } else {
        var ring = cfg;
        ring.emulate_ring = loop_kind == EMULATED;
        http::serve(ring, false) { ev, st, out => handle(ev, out); }
    };
    http::exit_on_error(e);
}

fn dial(port: i32, first: const u8[:]) -> http::Socket {
    for i in 500 {
        let s, e = http::connect("127.0.0.1", port, 5000);
        if e.code == 0 {
            assert(http::send_all(s, first, 1000).code == 0);
            // The loop takes them in this order, at times of their own.
            check::apart(20);
            return s;
        }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
}

// Reads s until its bytes hold what n times, or it ends, and says whether they
// do.
fn reads(s: http::Socket, what: const u8[:], n: i64 = 1) -> bool {
    var got: u8[>..]   = [];
    var buf: u8[16384] = [0; 16384];
    loop {
        var at = 0;
        var seen = 0;
        while seen < n {
            let k = find(got[at..], what);
            guard k >= 0 else { break; }
            at += k + what.len;
            seen++;
        }
        if seen == n { return true; }
        let k = http::recv(s, buf, 5000);
        guard k > 0 else { return false; }
        got.append(buf[..k]);
    }
}

// Whether s gives way: one that should has time to.
fn gone(s: http::Socket, should: bool) -> const u8[:] {
    var buf: u8[4096] = [0; 4096];
    let by = http::net_clock_ms() + (if should { 5000 } else { 200 });
    loop {
        let left = by - http::net_clock_ms();
        guard left > 0 else { return "stays"; }
        let n = http::recv(s, buf, left);
        if n == -http::EAGAIN || n == -http::ETIMEDOUT || n == -http::EINTR { continue; }
        guard n > 0 else { return "gone"; }
    }
}

// Which of all gives way first, or -1. A stalled loop can take two in the same
// millisecond, and then either is the oldest.
fn first_gone(all: const http::Socket[:]) -> i64 {
    var buf: u8[4096] = [0; 4096];
    let by = http::net_clock_ms() + 5000;
    while http::net_clock_ms() < by {
        for s, i in all {
            let n = http::recv(s, buf, 10);
            if n == 0 || n < 0 && n != -http::EAGAIN && n != -http::ETIMEDOUT && n != -http::EINTR { return i; }
        }
    }
    return -1;
}

fn hang_up(all: http::Socket[>..]&) {
    for &s in all { http::hangup(s); }
    all.clear();
    // For the loop to see them close.
    sleep_ms(200);
}

fn get(path: const u8[:]) -> u8[>..] { return str("GET ", path, " HTTP/1.1\r\nHost: x\r\n\r\n"); }

// Three busy ones, and one that was answered and then sends next, all past
// their 500 ms: which goes for a new client.
fn again(port: i32, name: const u8[:], first: const u8[:], says: const u8[:], next: const u8[:], other: i32) {
    var all: http::Socket[>..] = [];
    for i in 3 { all.push(dial(port, HALF)); }
    let used = dial(other, first);
    assert(reads(used, says));
    assert(http::send_all(used, next, 1000).code == 0);
    all.push(used);
    sleep_ms(700);
    all.push(dial(port, HALF));
    check::say(str("  ", name, ": ", gone(used, false), "; an older busy one: ", if first_gone(all[..3]) >= 0 { "gone" } else { "stays" }));
    hang_up(all);
}

thread_fn run(by: i64, port: i32, h2_port: i32) {
    again(port, "with part of a second head", get("/"), "answered", HALF, port);
    again(port, "marked once, with part of a body", get("/known"), "marked true",
          "POST /known HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhe", port);
    var h2: u8[>..] = [];
    h2.append(http::H2_PREFACE);
    http::h2_write_settings(h2, http::H2Settings { .. });
    var enc = http::hpack_table();
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", "GET");
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", "/");
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(h2, 1, fb, true);
    var next: u8[>..] = [];
    http::h2_write_headers(next, 3, fb, true);
    again(port, "h2, with part of a frame", h2, "answered", next[..12], h2_port);

    var all: http::Socket[>..] = [];
    let known = dial(port, get("/known"));
    assert(reads(known, "marked true"));
    for i in 2 { all.push(dial(port, HALF)); }
    let slow = dial(port, get("/big"));
    all.push(slow);
    all.push(known);
    sleep_ms(700);
    let turns = 138;
    var many: u8[>..] = [];
    for i in turns { many.append(get("/known")); }
    assert(http::send_all(known, many, 1000).code == 0);
    assert(reads(known, "marked true", turns));
    all.push(dial(port, HALF));
    let first = first_gone(all[..2]);
    // The whole answer, so that nothing of it is left to send.
    var buf: u8[65536] = [0; 65536];
    var got: i64       = 0;
    while got < BIG {
        let n = http::recv(slow, buf, 5000);
        guard n > 0 else { break; }
        got += n;
    }
    sleep_ms(100);
    all.push(dial(port, HALF));
    check::say(str("  behind many turns, a busy one: ", if first >= 0 { "gone" } else { "stays" }, "; the slow reader, with all of its answer ", got >= BIG, ": ",
          gone(slow, true), "; the other busy one: ", gone(all[if first == 0 { 1 } else { 0 }], false)));
    hang_up(all);
    check::said(by);
}

fn main() {
    let port = check::ports(6);
    let kinds = check::loops();
    var ids: i64[>..] = [];
    for kind, i: i32 in kinds {
        var cfg = http::Config { address: "127.0.0.1", port: port + 2 * i, workers: 1, max_conns: 4, max_trusted: 1,
                                 request_ms: 30000, body_ms: 30000, write_ms: 30000, linger_ms: 30000, .. };
        if !check::on_windows() { cfg.listeners.push(http::Listener { port: port + 2 * i + 1, h2c: true }); }
        ids.push(thread_spawn(worker, cfg, kind));
    }
    // Each loop's clients on a thread of their own.
    var names: const u8[:][..3] = [];
    for kind, i: i32 in kinds {
        names.push(["serve_epoll", "serve", "serve, emulated"][kind]);
        ids.push(thread_spawn(run, i as i64, port + 2 * i, if check::on_windows() { port + 2 * i } else { port + 2 * i + 1 }));
    }
    check::print_said(names);
    http::stop();
    for id in ids { thread_wait(id); }
}
