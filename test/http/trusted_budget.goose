// Config.memory_budget with max_trusted, on both loops, with a worker's share
// set to take two blocked writers: a third ends the oldest one the handler
// hasn't marked, itself if it's the only one, and a marked one only where all
// are.
import std;
import http from "../../";
import check from "../";

extern fn test_unbuffered(fd: i32) -> i32;

let SIZE: i64 = 32 << 20;

fn handle(ev: http::Event, out: http::Reply) {
    guard ev.kind == http::REQUEST else { return; }
    if ev.req.target == "/known" { assert(out.trust()); }
    var b: u8[>..] = [];
    b.resize(SIZE, 'b');
    assert(test_unbuffered(out.fd) == 0);
    http::respond(out, 200, "text/plain", b);
}

thread_fn worker(cfg: http::Config, epoll: bool) {
    let e = if epoll { http::serve_epoll(cfg, false) { ev, st, out => handle(ev, out); } }
            else { http::serve(cfg, false) { ev, st, out => handle(ev, out); } };
    http::exit_on_error(e);
}

// A client that asks for path and reads nothing yet, charged by the time this
// returns.
fn ask(port: i32, path: const u8[:]) -> http::Socket {
    for i in 500 {
        let s, e = http::connect("127.0.0.1", port, 1000);
        if e.code == 0 {
            assert(http::send_all(s, str("GET ", path, " HTTP/1.1\r\nHost: x\r\n\r\n"), 1000).code == 0);
            sleep_ms(500);
            return s;
        }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
}

// How s's response ends, read from here on.
fn end(s: http::Socket) -> const u8[:] {
    var buf: u8[65536] = [0; 65536];
    var got: i64       = 0;
    while got < SIZE {
        let n = http::recv(s, buf, 10000);
        if n == -http::EINTR { continue; }
        // Windows can call a reset an abort.
        if n == -http::ECONNRESET || n == -http::ECONNABORTED { return "reset"; }
        guard n > 0 else { return "closed"; }
        got += n;
    }
    return "whole";
}

fn run(port: i32) {
    var a = ask(port, "/known");
    var b = ask(port, "/");
    var c = ask(port, "/");
    print("  a marked one ", end(a), ", the others: ", end(b), ", ", end(c));
    http::hangup(b);
    http::hangup(c);
    var d = ask(port, "/known");
    var e = ask(port, "/known");
    var f = ask(port, "/");
    let alone = end(f);
    var g = ask(port, "/known");
    print("  behind two marked ones: ", alone, "; three marked: ", end(d), ", ", end(e), ", ", end(g));
    http::hangup(a);
    http::hangup(d);
    http::hangup(e);
    http::hangup(f);
    http::hangup(g);
}

fn main() {
    http::budget_share_set(2 * http::BLOCKED_RESERVE);
    defer http::budget_share_set(http::BUDGET_UNSET);
    let port = check::ports(2);
    var ids: i64[>..] = [];
    for i: i32 in 2 {
        guard i > 0 || !check::on_windows() else { continue; }
        let cfg = http::Config { address: "127.0.0.1", port: port + i, workers: 1, max_conns: 16, max_trusted: 8, .. };
        ids.push(thread_spawn(worker, cfg, i == 0));
    }
    if !check::on_windows() {
        print("serve_epoll");
        run(port);
    }
    print("serve");
    run(port + 1);
    http::stop();
    for id in ids { thread_wait(id); }
}
