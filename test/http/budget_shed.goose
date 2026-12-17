// Config.memory_budget on both loops, with a worker's share set to take one
// blocked writer: a client that pipelines requests for large responses and
// doesn't read is charged, a second one is shed with a reset, and the first
// then gets every response, after which a third is charged in its place.
// Windows lacks serve_epoll.
import std;
import http from "../../";

let MIB: i64 = 1048576;
let BIG: i64 = 1048576;
let REQUESTS: i64 = 32;
let GET = "GET /big HTTP/1.1\r\nHost: x\r\n\r\n";

fn handle(req: http::Request, body: const u8[:], out: http::Reply) {
    var big: u8[>..] = [];
    big.resize(BIG, 'b');
    http::respond(out, 200, "text/plain", big);
}

thread_fn on_ring(cfg: http::Config) {
    let e = http::serve(cfg) { req, body, out => handle(req, body, out); };
    if e.code != 0 { http::report(e); }
}

thread_fn on_epoll(cfg: http::Config) {
    let e = http::serve_epoll(cfg) { req, body, out => handle(req, body, out); };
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

// A connection that asks for REQUESTS large responses at once.
fn flood(port: i32) -> http::Socket {
    let s = dial(port);
    var out: u8[>..] = [];
    for i in REQUESTS { out.append(GET); }
    assert(http::send_all(s, out, 1000).code == 0);
    return s;
}

// The bytes s gets until it has want, closes, or is reset, within 10 s.
fn take(s: http::Socket, want: i64) -> i64 {
    var buf: u8[65536] = [0; 65536];
    var got: i64 = 0;
    let until = http::net_clock_ms() + 10000;
    while got < want && http::net_clock_ms() < until {
        let n = http::recv(s, buf, 1000);
        if n == -http::EAGAIN || n == -http::ETIMEDOUT || n == -http::EINTR { continue; }
        if n <= 0 { break; }
        got += n;
    }
    return got;
}

fn whole(got: i64, all: i64) -> u8[>..] {
    return if got == all { str("every response") } else { str(got, " of ", all, " bytes") };
}

fn run(name: const u8[:], epoll: bool) {
    let port = 20000 + (random_seed() % 20000) as i32;
    // A share of 4.5 MiB: one charge of 3 MiB fits, two don't. The worker
    // measures its baseline as it starts, a little above this one.
    let budget = (9 * MIB / 2 + http::resident()) / 3 * 4;
    let cfg = http::Config { address: "127.0.0.1", port: port, workers: 1, memory_budget: budget, .. };
    let w = if epoll { thread_spawn(on_epoll, cfg) } else { thread_spawn(on_ring, cfg) };
    // A response's size, from one whole response on a connection that reads.
    var probe = dial(port);
    assert(http::send_all(probe, GET, 1000).code == 0);
    var head: u8[>..] = [];
    var buf: u8[4096] = [0; 4096];
    while find(head, "\r\n\r\n") < 0 {
        let n = http::recv(probe, buf, 1000);
        assert(n > 0);
        head.append(buf[..n]);
    }
    let size = find(head, "\r\n\r\n") + 4 + BIG;
    take(probe, size - head.len);
    http::hangup(probe);
    let all = REQUESTS * size;

    var a = flood(port);
    // Until a's socket fills and the loop stops answering it.
    sleep_ms(500);
    var b = flood(port);
    sleep_ms(500);
    let got_b = take(b, all);
    print(name, ": the second blocked writer ", if got_b < all { "is shed" } else { "kept" });
    print(name, ": the first gets ", whole(take(a, all), all));
    var c = flood(port);
    sleep_ms(500);
    print(name, ": a third, once the first drained, gets ", whole(take(c, all), all));
    http::hangup(a);
    http::hangup(b);
    http::hangup(c);
    http::stop();
    thread_wait(w);
}

fn main() {
    run("serve", false);
    run("serve_epoll", true);
}
