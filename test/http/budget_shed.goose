// Config.memory_budget on both loops, with a worker's share set to take one
// blocked writer. A client that pipelines requests for large responses and
// doesn't read loses its place to the next blocked writer. A slow file
// download survives both.
// Windows lacks serve_epoll.
import std;
import http from "../../";

let MIB:      i64 = 1048576;
let REQUESTS: i64 = 32;
let BIG = "GET /big HTTP/1.1\r\nHost: x\r\n\r\n";
let HUGE = "GET /huge HTTP/1.1\r\nHost: x\r\n\r\n";
let FILE_GET = "GET /file HTTP/1.1\r\nHost: x\r\n\r\n";
let NAME = "test_budget_shed.tmp";

fn handle(req: http::Request, body: const u8[:], out: http::Reply) {
    if req.target == "/file" {
        let f, status = http::open_file(NAME);
        assert(status == 200);
        var file = http::FileBody { .. };
        http::serve_file(req, out, f, "application/octet-stream", file);
        assert(!http::send_file(out, file));
        http::end(out);
        return;
    }
    var b: u8[>..] = [];
    b.resize(if req.target == "/huge" { 32 * MIB } else { MIB }, 'b');
    http::respond(out, 200, "text/plain", b);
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

// A connection that sends request n times at once.
fn ask(port: i32, request: const u8[:], n: i64) -> http::Socket {
    let s = dial(port);
    var out: u8[>..] = [];
    for i in n { out.append(request); }
    assert(http::send_all(s, out, 1000).code == 0);
    return s;
}

// The bytes s gets until it has want, closes, or is reset, within 10 s, and
// whether a reset ended it.
fn take(s: http::Socket, want: i64) -> i64, bool {
    var buf: u8[65536] = [0; 65536];
    var got: i64       = 0;
    let until = http::net_clock_ms() + 10000;
    while got < want && http::net_clock_ms() < until {
        let n = http::recv(s, buf, 1000);
        if n == -http::EAGAIN || n == -http::ETIMEDOUT || n == -http::EINTR { continue; }
        if n <= 0 { return got, n == -http::ECONNRESET; }
        got += n;
    }
    return got, false;
}

// The size of request's response, from one on a connection that reads.
fn size_of(port: i32, request: const u8[:]) -> i64 {
    var probe = ask(port, request, 1);
    var head: u8[>..]  = [];
    var buf:  u8[4096] = [0; 4096];
    while find(head, "\r\n\r\n") < 0 {
        let n = http::recv(probe, buf, 1000);
        assert(n > 0);
        head.append(buf[..n]);
    }
    let at = find(head, "Content-Length: ") + 16;
    let length, ok = parse_int(head[at..at + find(head[at..], "\r\n")]);
    assert(ok);
    let size = find(head, "\r\n\r\n") + 4 + length;
    take(probe, size - head.len);
    http::hangup(probe);
    return size;
}

fn whole(got: i64, all: i64) -> u8[>..] {
    return if got == all { str("every byte") } else { str(got, " of ", all, " bytes") };
}

fn verdict(got: i64, all: i64, reset: bool) -> u8[>..] {
    return if reset { str("is reset") } else if got < all { str("is closed") } else { str("is kept") };
}

fn blocked_writers(name: const u8[:], port: i32, what: const u8[:], request: const u8[:], n: i64) {
    let all = n * size_of(port, request);
    var a = ask(port, request, n);
    // The client can't see when the loop charges a; until then, b would be
    // the one charged.
    sleep_ms(500);
    var b = ask(port, request, n);
    // On epoll, a charge comes when the socket stops taking what it's sent,
    // which a client that reads at once may never let happen.
    sleep_ms(300);
    let got_a, reset = take(a, all);
    print(name, ", ", what, ": the first blocked writer ", verdict(got_a, all, reset));
    let got_b, rb = take(b, all);
    print(name, ", ", what, ": the second gets ", whole(got_b, all));
    var c = ask(port, request, n);
    let got_c, rc = take(c, all);
    print(name, ", ", what, ": a third, once the second drained, gets ", whole(got_c, all));
    // A charge the second kept after it drained would be the oldest, and the
    // third's charge would have reset it.
    let one = all / n;
    assert(http::send_all(b, request, 1000).code == 0);
    let again, ra = take(b, one);
    print(name, ", ", what, ": the second, asked again, gets ", whole(again, one));
    http::hangup(a);
    http::hangup(b);
    http::hangup(c);
}

fn run(name: const u8[:], epoll: bool) {
    // Below the ephemeral ports (32768 up), where another test's client blocks the bind.
    let port = 20000 + (random_seed() % 9000) as i32;
    let cfg = http::Config { address: "127.0.0.1", port: port, workers: 1, .. };
    let w = if epoll { thread_spawn(on_epoll, cfg) } else { thread_spawn(on_ring, cfg) };
    let size = size_of(port, FILE_GET);
    var file = ask(port, FILE_GET, 1);
    sleep_ms(300);
    blocked_writers(name, port, "pipelined", BIG, REQUESTS);
    let got, reset = take(file, size);
    print(name, ": the slow file reader gets ", whole(got, size));
    http::hangup(file);
    blocked_writers(name, port, "one response", HUGE, 1);
    http::stop();
    thread_wait(w);
}

fn main() {
    var data: u8[>..] = [];
    data.resize(16 * MIB, 'f');
    assert(write_file(NAME, data));
    defer assert(delete_file(NAME));
    http::budget_share_set(http::BLOCKED_RESERVE);
    defer http::budget_share_set(http::BUDGET_UNSET);
    run("serve", false);
    run("serve_epoll", true);
}
