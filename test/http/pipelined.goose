// Pipelined requests on serve's ring (io_uring where there is one), the
// emulated ring, and direct descriptors. Behind exchanges that wait, the
// loop holds what arrived until each wait ends, and then answers what it
// holds, in order: 1,500 waits, a body longer than the read buffer, and a
// request split over two writes. A client that leaves while its exchange
// waits, with a byte of its next request held, is let go at once.
import std;
import http from "../../";
import check from "../";

struct St { n: i64 = 0, got: i64 = 0 }

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST {
        let t = ev.req.target;
        if starts_with(t, "/wait/") {
            let n, ok = parse_int(t[6..]);
            st.n = n;
            let to = http::later(out, 5000);
            http::wake(to, 0);
        } else if t == "/body" {
            st.got = ev.data.len;
            if ev.whole { http::respond(out, 200, "text/plain", str("body ", st.got)); }
        } else if t == "/hang" {
            http::later(out, 3000);
        }
    } else if ev.kind == http::WAKE {
        http::respond(out, 200, "text/plain", str("w", st.n));
    } else if ev.kind == http::BODY {
        st.got += ev.data.len;
    } else if ev.kind == http::END {
        http::respond(out, 200, "text/plain", str("body ", st.got));
    }
}

// serve's ring is 0.
let EMULATED = 1;
let DIRECT = 2;

thread_fn worker(cfg: http::Config, kind: i64) {
    var c = cfg;
    c.emulate_ring = kind == EMULATED;
    c.ring_direct = kind == DIRECT;
    let e = http::serve(c, St { .. }) { ev, st, out => handle(ev, st, out); };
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

// The bodies of the first n responses on s, read within ms, joined by
// spaces; fewer if the time runs out or s closes.
fn bodies(s: http::Socket, n: i64, ms: i64) -> u8[>..] {
    var got: u8[>..]   = [];
    var out: u8[>..]   = [];
    var buf: u8[16384] = [0; 16384];
    var at = 0;
    var seen = 0;
    let until = http::net_clock_ms() + ms;
    while seen < n && http::net_clock_ms() < until {
        // Each whole response in got, from at.
        loop {
            let head = find(got[at..], "\r\n\r\n");
            guard head >= 0 else { break; }
            let cl = find(got[at..at + head], "Content-Length: ");
            assert(cl >= 0);
            let eol = find(got[at + cl..], "\r\n");
            let len, ok = parse_int(got[at + cl + 16..at + cl + eol]);
            let b0 = at + head + 4;
            guard b0 + len <= got.len else { break; }
            if seen > 0 { out.append(" "); }
            out.append(got[b0..b0 + len]);
            at = b0 + len;
            seen++;
        }
        guard seen < n else { break; }
        let k = http::recv(s, buf, 100);
        if k == -http::EAGAIN || k == -http::EINTR || k == -http::ETIMEDOUT { continue; }
        guard k > 0 else { break; }
        got.append(buf[..k]);
    }
    return out;
}

fn held_behind_waits(port: i32) {
    let waits = 1500;
    var s = dial(port);
    var data: u8[>..] = [];
    var want: u8[>..] = [];
    for i in waits {
        format(data, "GET /wait/", i, " HTTP/1.1\r\nHost: x\r\n\r\n");
        if i > 0 { want.append(" "); }
        format(want, "w", i);
    }
    data.append("POST /body HTTP/1.1\r\nHost: x\r\nContent-Length: 20000\r\n\r\n");
    for i in 20000 { data.push('x'); }
    format(want, " body 20000 w", waits);
    // The last request's start now, and its end once the server has had it.
    let last = str("GET /wait/", waits, " HTTP/1.1\r\nHost: x\r\n\r\n");
    data.append(last[..10]);
    assert(http::send_all(s, data, 5000).code == 0);
    sleep_ms(50);
    assert(http::send_all(s, last[10..], 5000).code == 0);
    let got = bodies(s, waits + 2, 20000);
    print("  1,500 waits, a 20,000-byte body, and a request in two writes, answered in order: ", got == want);
    http::hangup(s);
}

fn leaves(port: i32) {
    var s = dial(port);
    assert(http::send_all(s, "GET /hang HTTP/1.1\r\nHost: x\r\n\r\nG", 2000).code == 0);
    sleep_ms(50);
    http::net_shutdown(s.fd, http::SHUT_WR);
    let t0 = http::net_clock_ms();
    var buf: u8[4096] = [0; 4096];
    var k = 0;
    loop {
        k = http::recv(s, buf, 5000);
        guard k > 0 else { break; }
    }
    // The wait's own end is 3 s away.
    print("  a client that leaves behind a wait, with a byte held, is let go at once: ", k == 0 && http::net_clock_ms() - t0 < 1500);
    http::hangup(s);
}

fn main() {
    let port = check::ports(3);
    var w: i64[>..] = [];
    for kind in 3 {
        let cfg = http::Config { address: "127.0.0.1", port: port + kind as i32, workers: 1, mail_slots: 64, max_waiting: 64, .. };
        w.push(thread_spawn(worker, cfg, kind));
    }
    for kind in 3 {
        print(["serve", "serve, emulated", "serve, direct descriptors"][kind]);
        held_behind_waits(port + kind as i32);
        leaves(port + kind as i32);
    }
    http::stop();
    for t in w { thread_wait(t); }
}
