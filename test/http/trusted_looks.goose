// Config.max_trusted: requests don't make a full worker look through its
// connections for one to give way, on serve_epoll, serve's ring, and the
// emulated ring. Clients wait while all 200 places are taken, and between two
// looks for a place come 300 requests of one connection, or one of each.
import std;
import http from "../../";
import check from "../";

let PLACES = 200;
let ROUNDS = 5;

let EPOLL = 0;
let RING = 1;
let EMULATED = 2;

fn handle(ev: http::Event, out: http::Reply) {
    guard ev.kind == http::REQUEST else { return; }
    // Meanwhile, the others' requests come.
    if ev.req.target == "/hold" { sleep_ms(60); }
    http::respond(out, 200, "text/plain", str("marked ", out.trust(), ", looks ", http::guest_looks, ";"));
}

thread_fn worker(cfg: http::Config, loop_kind: i64) {
    // No look because of the time.
    http::guest_look_ms = 1 << 30;
    let e = if loop_kind == EPOLL {
        http::serve_epoll(cfg, false) { ev, st, out => handle(ev, out); }
    } else {
        var ring = cfg;
        ring.emulate_ring = loop_kind == EMULATED;
        http::serve(ring, false) { ev, st, out => handle(ev, out); }
    };
    if e.code != 0 { http::report(e); }
}

fn dial(port: i32) -> http::Socket {
    for i in 500 {
        let s, e = http::connect("127.0.0.1", port, 5000);
        if e.code == 0 { return s; }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
}

fn send(s: http::Socket, path: const u8[:], n: i64 = 1) {
    var all: u8[>..] = [];
    for i in n { all.append(str("GET ", path, " HTTP/1.1\r\nHost: x\r\n\r\n")); }
    assert(http::send_all(s, all, 5000).code == 0);
}

// Reads n answers of a marked connection, and returns the looks the last says.
fn looks(s: http::Socket, n: i64 = 1) -> i64 {
    let says = "marked true, looks ";
    var got: u8[>..]   = [];
    var buf: u8[16384] = [0; 16384];
    var at = 0;
    var last = 0;
    var seen = 0;
    while seen < n {
        let k = find(got[at..], says);
        let end = if k < 0 { -1 } else { find(got[at + k..], ";") };
        if end < 0 {
            let r = http::recv(s, buf, 5000);
            assert(r > 0);
            got.append(buf[..r]);
            continue;
        }
        last = 0;
        for c in got[at + k + says.len..at + k + end] { last = last * 10 + (c - '0'); }
        at += k + end;
        seen++;
    }
    return last;
}

fn run(port: i32) {
    var marked: http::Socket[>..] = [];
    for i in PLACES - 1 {
        marked.push(dial(port));
        send(marked[i], "/");
        looks(marked[i]);
    }
    // The last place, and clients that wait for one.
    var rest: http::Socket[>..] = [];
    for i in 4 {
        rest.push(dial(port));
        assert(http::send_all(rest[i], "GET / HTTP/1.1\r\nHo", 5000).code == 0);
        sleep_ms(20);
    }

    send(marked[0], "/");
    let first = looks(marked[0]);
    for round in ROUNDS {
        send(marked[0], "/", 300);
        looks(marked[0], 300);
    }
    send(marked[0], "/");
    let second = looks(marked[0]);
    for round in ROUNDS {
        send(marked[0], "/hold");
        sleep_ms(10);
        for s in marked[1..] { send(s, "/"); }
        for s in marked { looks(s); }
    }
    send(marked[0], "/");
    let third = looks(marked[0]);
    print("  looks for requests of one connection: ", second - first, "; of all: ", third - second);
    for &s in marked { http::hangup(s); }
    for &s in rest { http::hangup(s); }
}

fn main() {
    let port = check::ports(3);
    let kinds = [EPOLL, RING, EMULATED];
    var ids: i64[>..] = [];
    for kind, i: i32 in kinds {
        let cfg = http::Config { address: "127.0.0.1", port: port + i, workers: 1, max_conns: PLACES, max_trusted: PLACES - 1,
                                 request_ms: 30000, .. };
        ids.push(thread_spawn(worker, cfg, kind));
    }
    for kind, i: i32 in kinds {
        print(["serve_epoll", "serve", "serve, emulated"][kind]);
        run(port + i);
    }
    http::stop();
    for id in ids { thread_wait(id); }
}
