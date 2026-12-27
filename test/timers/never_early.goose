// A later's wait never ends before its time, on serve and serve_epoll, while
// other requests wake the loop often, so that a timer falls due at the first
// pass its deadline allows. The loops listen on Unix sockets in TMPDIR, as
// later_waits_epoll's do.
import std;
import os;
import http from "../../";

let WAIT_MS = 2;
let WAITS = 100;

fn unix_address(name: const u8[:]) -> u8[>..] {
    var dir: u8[>..] = [];
    var a:   u8[>..] = [];
    if env("TMPDIR", dir) && dir.len > 0 { format(a, "unix:", dir, "/", name); }
    else { format(a, "unix:", name); }
    return a;
}

// /wait answers after WAIT_MS, saying whether that much time passed since
// its REQUEST call; anything else answers at once.
struct St { at: i64 = 0 }

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST {
        if ev.req.target == "/wait" {
            st.at = clock_ns();
            http::later(out, WAIT_MS);
        } else {
            http::respond(out, 200, "text/plain", "now");
        }
    } else if ev.kind == http::TIMEOUT {
        let early = clock_ns() - st.at < WAIT_MS * 1000000;
        http::respond(out, 200, "text/plain", if early { "early" } else { "ok" });
    }
}

thread_fn ring_worker(cfg: http::Config) {
    http::report(http::serve(cfg, St { .. }) { ev, st, out => handle(ev, st, out); });
}

thread_fn epoll_worker(cfg: http::Config) {
    http::report(http::serve_epoll(cfg, St { .. }) { ev, st, out => handle(ev, st, out); });
}

// The body of a request for path to the loop at address, on a connection of
// its own; empty once the loop no longer takes connections.
fn get(address: const u8[:], path: const u8[:]) -> u8[>..] {
    var got: u8[>..] = [];
    let s, e = http::connect(address, 0, 1000);
    guard e.code == 0 else { return got; }
    var req: u8[>..] = [];
    format(req, "GET ", path, " HTTP/1.1\r\nHost: test\r\nConnection: close\r\n\r\n");
    if http::send_all(s, req, 5000).code == 0 {
        var buf: u8[4096] = [0; 4096];
        loop {
            let n = http::recv(s, buf, 10000);
            if n <= 0 { break; }
            got.append(buf[..n]);
        }
    }
    http::hangup(s);
    let head = find(got, "\r\n\r\n");
    guard head > 0 else { got.clear(); return got; }
    var body: u8[>..] = [];
    body.append(got[head + 4..]);
    return body;
}

// Requests that answer at once, back to back, until the loops stop.
thread_fn noise(address: u8[..128]) {
    for i in 500 {
        if get(address, "/").len > 0 { break; }
        sleep_ms(10);
    }
    while get(address, "/").len > 0 {}
}

// Returns the thread of noise it started, which ends at the stop.
fn waits(name: const u8[:], address: const u8[:]) -> i64 {
    var at: u8[..128] = "";
    at.append(address);
    let t = thread_spawn(noise, at);
    var early = 0;
    var answered = 0;
    for i in 500 {
        if get(address, "/").len > 0 { break; }
        sleep_ms(10);
    }
    for i in WAITS {
        let body = get(address, "/wait");
        if body == "ok" { answered++; }
        if body == "early" { early++; answered++; }
    }
    print(name, ": ", answered, " answered, ", early, " early");
    return t;
}

fn main() {
    let r = unix_address("ring.sock");
    let w = thread_spawn(ring_worker, http::Config { address: r, workers: 1, mail_slots: 16, max_waiting: 16, .. });
    let e = unix_address("epoll.sock");
    let w2 = thread_spawn(epoll_worker, http::Config { address: e, workers: 1, mail_slots: 16, max_waiting: 16, .. });
    let n = waits("serve", r);
    let n2 = waits("serve_epoll", e);
    http::stop();
    for t in [w, w2, n, n2] { thread_wait(t); }
}
