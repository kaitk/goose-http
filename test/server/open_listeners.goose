// http::open_listeners opens the workers' listeners before any of them runs,
// for serve and serve_epoll: a port that can't be had comes back to main with
// its number, and leaves none of the Config's others open; clients that
// connect before the workers start are served; two Configs, each with workers
// of its own, don't take each other's; a Unix socket's workers share one; and
// http::close_listeners closes what no loop took.
// Windows lacks serve_epoll and Unix sockets.
import std;
import os;
import http from "../../";
import check from "../";

let EARLY = 8;

struct Name { text: u8[..32] }

thread_fn on_ring(cfg: http::Config, name: Name) {
    http::exit_on_error(http::serve(cfg) { req, body, out => http::respond(out, 200, "text/plain", name.text); });
}

thread_fn on_epoll(cfg: http::Config, name: Name) {
    http::exit_on_error(http::serve_epoll(cfg) { req, body, out => http::respond(out, 200, "text/plain", name.text); });
}

// Runs cfg's workers on a thread of their own.
thread_fn server(cfg: http::Config, name: Name, epoll: bool) {
    if epoll { http::run(cfg, name, on_epoll); } else { http::run(cfg, name, on_ring); }
}

fn told(what: const u8[:], e: http::Error, port: i32) {
    let why = if e.code == 0 { "opened" } else if e.code == http::EADDRINUSE { "in use" } else if e.code == http::EINVAL { "invalid" } else { "other" };
    print("  ", what, ": ", e.call, " ", why, ", port + ", if e.port == 0 { 0 } else { e.port - port });
}

// Whether nothing listens on port.
fn free(port: i32) -> bool {
    let a, ok = http::address("127.0.0.1");
    let fd = http::net_listen(a.ip, port, 1, 0);
    if fd >= 0 { http::net_close(fd); }
    return fd >= 0;
}

// A connection to address that has sent its request.
fn ask(address: const u8[:], port: i32) -> http::Socket {
    let s, e = http::connect(address, port, 5000);
    http::exit_on_error(e);
    http::exit_on_error(http::send_all(s, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 5000));
    return s;
}

fn answer(s: http::Socket) -> u8[>..] {
    var got: u8[>..]  = [];
    var buf: u8[4096] = [0; 4096];
    loop {
        let n = http::recv(s, buf, 10000);
        guard n > 0 else { break; }
        got.append(buf[..n]);
    }
    http::hangup(s);
    let head = find(got, "\r\n\r\n");
    var body: u8[>..] = [];
    if head >= 0 { body.append(got[head + 4..]); }
    return body;
}

fn answers(what: const u8[:], early: http::Socket[:], want: const u8[:]) {
    var n = 0;
    for s in early { if answer(s) == want { n++; } }
    print("  ", what, ": ", n, " of ", early.len, " early clients answered");
}

// Opens and starts two servers on ports from port on, and one on a Unix
// socket, and returns their threads.
fn serves(epoll: bool, port: i32, ids: i64[>..]&) {
    print(if epoll { "serve_epoll:" } else { "serve:" });
    var cfg = http::Config { address: "127.0.0.1", port: port, workers: 2, .. };
    cfg.listeners.push(http::Listener { port: port + 1, .. });
    let other = http::Config { address: "127.0.0.1", port: port + 2, workers: 2, .. };

    let a, ok = http::address("127.0.0.1");
    let taken = http::net_listen(a.ip, port + 1, 1, 0);
    assert(taken >= 0);
    told("one port taken", http::open_listeners(cfg), port);
    print("  the other left closed: ", free(port));
    http::net_close(taken);

    told("both free", http::open_listeners(cfg), port);
    told("again", http::open_listeners(cfg), port);
    told("another Config", http::open_listeners(other), port);
    var dir:  u8[>..] = [];
    var unix: u8[>..] = [];
    assert(env("TMPDIR", dir));
    format(unix, "unix:", dir, if epoll { "/epoll" } else { "/ring" });
    let local = http::Config { address: unix, workers: 2, .. };
    told("a Unix socket", http::open_listeners(local), 0);

    var first:  http::Socket[>..] = [];
    var second: http::Socket[>..] = [];
    var third:  http::Socket[>..] = [];
    var fourth: http::Socket[>..] = [];
    for i in EARLY {
        first.push(ask("127.0.0.1", port));
        second.push(ask("127.0.0.1", port + 1));
        third.push(ask("127.0.0.1", port + 2));
        fourth.push(ask(unix, 0));
    }
    ids.push(thread_spawn(server, cfg, Name { "first" }, epoll));
    ids.push(thread_spawn(server, other, Name { "other" }, epoll));
    ids.push(thread_spawn(server, local, Name { "local" }, epoll));
    answers("its port", first, "first");
    answers("its second listener", second, "first");
    answers("the other Config's port", third, "other");
    answers("the Unix socket", fourth, "local");
    print("  a later client: ", answer(ask("127.0.0.1", port)));
}

fn main() {
    let port = check::ports(7);
    print("refused before any port opens:");
    told("no address", http::open_listeners(http::Config { address: "nowhere", port: port, .. }), port);
    told("a budget too small", http::open_listeners(http::Config { port: port, memory_budget: 1, .. }), port);
    var twice = http::Config { address: "127.0.0.1", port: port, workers: 2, .. };
    twice.listeners.push(http::Listener { port: port, .. });
    told("a port twice", http::open_listeners(twice), port);
    print("closed unused:");
    told("opened", http::open_listeners(http::Config { address: "127.0.0.1", port: port + 6, workers: 2, .. }), port);
    let held = !free(port + 6);
    http::close_listeners();
    print("  held: ", held, ", then free: ", free(port + 6));

    var ids: i64[>..] = [];
    serves(false, port, ids);
    serves(true, port + 3, ids);
    http::stop();
    for id in ids { thread_wait(id); }
    var all = true;
    for i: i32 in 6 { all = all && free(port + i); }
    print("every port free after the stop: ", all);
}
