// A response without an end, from a handler that writes slower than its client
// reads, doesn't keep the worker: another client is answered meanwhile, on
// every loop, over HTTP/1.1 and h2c. The socket takes each piece at once, so
// only the loop's own limit on a turn ends it (ROUNDS, H2_TURN).
// Windows lacks serve_epoll.
import std;
import http from "../../";
import check from "../";
import http.h2frame;
import http.hpack;

fn handle(ev: http::Event, out: http::Reply) {
    if ev.kind == http::REQUEST && ev.req.target == "/more" { http::begin(out, 200, -1); return; }
    if ev.kind == http::REQUEST { http::respond(out, 200, "text/plain", "ok"); return; }
    guard ev.kind == http::MORE else { return; }
    sleep_ms(1);
    var body: u8[>..] = [];
    // serve goes on to others after 1 MiB of h2 output (H2_TURN): 64 calls,
    // whose sleeps a busy machine makes many times longer.
    body.resize(16384, 'm');
    http::send(out, body);
}
thread_fn worker(cfg: http::Config, kind: i64) {
    var own = cfg;
    own.emulate_ring = kind == 2;
    let e = if kind == 0 { http::serve_epoll(own, false) { ev, st, out => handle(ev, out); } }
            else { http::serve(own, false) { ev, st, out => handle(ev, out); } };
    http::exit_on_error(e);
}
thread_fn reader(port: i32, h2: bool) {
    let s, e = http::connect("127.0.0.1", port, 1000);
    assert(e.code == 0);
    var out: u8[>..] = [];
    if h2 {
        var enc = http::hpack_table();
        out.append(http::H2_PREFACE);
        http::h2_write_settings(out, http::H2Settings { initial_window_size: http::H2_MAX_WINDOW, .. });
        http::h2_write_window_update(out, 0, http::H2_MAX_WINDOW - http::H2_INITIAL_WINDOW);
        var fb: u8[>..] = [];
        http::hpack_encode(enc, fb, ":method", "GET"); http::hpack_encode(enc, fb, ":scheme", "http");
        http::hpack_encode(enc, fb, ":path", "/more"); http::hpack_encode(enc, fb, ":authority", "x");
        http::h2_write_headers(out, 1, fb, true);
    } else { out.append("GET /more HTTP/1.1\r\nHost: x\r\n\r\n"); }
    assert(http::send_all(s, out, 1000).code == 0);
    var buf: u8[65536] = [0; 65536];
    let end = http::net_clock_ms() + 5000;
    while http::net_clock_ms() < end { if http::recv(s, buf, 100) == 0 { break; } }
    http::hangup(s);
}
fn main() {
    let names = ["serve_epoll", "serve", "serve, emulated"];
    let kinds = check::loops();
    let port = check::ports(2 * kinds.len as i32);
    var ids: i64[>..] = [];
    for kind, k in kinds { for h2 in 2 {
        let at = port + 2 * k as i32 + h2 as i32;
        ids.push(thread_spawn(worker, http::Config { address: "127.0.0.1", port: at, workers: 1, h2c: h2 == 1, .. }, kind));
    } }
    sleep_ms(300);
    for kind, k in kinds { for h2 in 2 { thread_spawn(reader, port + 2 * k as i32 + h2 as i32, h2 == 1); } }
    sleep_ms(500);
    var socks: http::Socket[>..] = [];
    let t0 = http::net_clock_ms();
    for kind, k in kinds { for h2 in 2 {
        let s, e = http::connect("127.0.0.1", port + 2 * k as i32 + h2 as i32, 1000);
        http::send_all(s, "GET / HTTP/1.1\r\nHost: x\r\n\r\n", 1000);
        socks.push(s);
    } }
    var buf: u8[4096] = [0; 4096];
    var at:  i64[>..] = [];
    for s in socks { at.push(-1); }
    while http::net_clock_ms() - t0 < 3000 {
        for s, j in socks {
            guard at[j] < 0 else { continue; }
            // On h2c a GOAWAY is an answer too.
            if http::recv(s, buf) > 0 { at[j] = http::net_clock_ms() - t0; }
        }
        sleep_ms(1);
    }
    for t, j in at {
        print(names[kinds[j / 2]], if j % 2 == 1 { ", h2c" } else { ", HTTP/1.1" }, ": another client answered meanwhile ", t >= 0);
    }
    exit(0);
}
