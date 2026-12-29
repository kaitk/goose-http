// A handler that takes back the mark of another connection (http::mark), on
// serve_epoll, serve's ring, and the emulated ring, each with 4 places, 2 of
// them for marked connections:
//
// - The third client takes the place of the first's mark, and the first gives
//   way, though it's in the middle of a request.
// - A mark ends with the next request's head on its connection, and with the
//   connection. One in the same slot since isn't taken for it.
// - unmark returns whether the mark held, so that none is counted twice.
import std;
import http from "../../";
import check from "../";

let EPOLL = 0;
let RING = 1;
let EMULATED = 2;

// The marks given, in their order, and the slot of each.
struct App { all: http::Mark[>..] }

fn handle(ev: http::Event, app: App&, out: http::Reply) {
    guard ev.kind == http::REQUEST else { return; }
    let path = ev.req.target;
    if path == "/mark" || path == "/hold" {
        let held = http::trust(out);
        if held { app.all.push(http::mark(out)); }
        if path == "/hold" { return; }
        http::respond(out, 200, "text/plain", str("marked ", held, "."));
    } else if path == "/oldest" {
        let first = http::unmark(app.all[0]);
        let again = http::unmark(app.all[0]);
        http::respond(out, 200, "text/plain", str("took ", first, ", again ", again, ", marked ", http::trust(out), "."));
    } else {
        var said: u8[>..] = "";
        said.append("holds");
        for m in app.all { said.append(if http::marked(m) { " yes" } else { " no" }); }
        said.append(if http::marked(http::mark(out)) { ", own yes." } else { ", own no." });
        // The first again: an ended mark takes nothing from who has its slot now.
        http::unmark(app.all[0]);
        http::respond(out, 200, "text/plain", said);
    }
}

thread_fn worker(cfg: http::Config, loop_kind: i64) {
    var app = App { all: [] };
    let e = if loop_kind == EPOLL {
        http::serve_epoll(cfg, false) { ev, st, out => handle(ev, app, out); }
    } else {
        var ring = cfg;
        ring.emulate_ring = loop_kind == EMULATED;
        http::serve(ring, false) { ev, st, out => handle(ev, app, out); }
    };
    http::exit_on_error(e);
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

fn send(s: http::Socket, text: const u8[:]) { assert(http::send_all(s, text, 1000).code == 0); }

// The body of the answer to a request for path on s.
fn ask(s: http::Socket, path: const u8[:]) -> u8[>..] {
    send(s, str("GET ", path, " HTTP/1.1\r\nHost: x\r\n\r\n"));
    var got: u8[>..]  = [];
    var buf: u8[4096] = [0; 4096];
    let by = http::net_clock_ms() + 5000;
    while !ends_with(got, ".") && http::net_clock_ms() < by {
        let n = http::recv(s, buf, by - http::net_clock_ms());
        guard n > 0 else { break; }
        got.append(buf[..n]);
    }
    let at = find(got, "\r\n\r\n");
    var body: u8[>..] = [];
    body.append(if at < 0 { "nothing" } else { got[at + 4..] });
    return body;
}

// Whether s has ended after ms at most.
fn gone(s: http::Socket, ms: i64) -> const u8[:] {
    var buf: u8[4096] = [0; 4096];
    let by = http::net_clock_ms() + ms;
    while http::net_clock_ms() < by {
        let n = http::recv(s, buf, by - http::net_clock_ms());
        if n == 0 || n < 0 && n != -http::EAGAIN && n != -http::ETIMEDOUT && n != -http::EINTR { return "gone"; }
    }
    return "stays";
}

fn run(port: i32) {
    var one = dial(port);
    send(one, "POST /hold HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n");
    sleep_ms(50);
    var two = dial(port);
    print("  the second: ", ask(two, "/mark"));
    var three = dial(port);
    print("  the third: ", ask(three, "/mark"), " It asks for the first's: ", ask(three, "/oldest"));
    print("  the marks: ", ask(three, "/list"));

    // Two that say nothing take the places of the third, whose last request
    // marked nothing, and then of the first, which is busy.
    sleep_ms(600);
    var silent = dial(port);
    var more = dial(port);
    print("  the third: ", gone(three, 5000));
    var last = dial(port);
    print("  the first: ", gone(one, 5000), "; the second: ", gone(two, 200));

    // The second's next head ends its mark, and it gets another.
    print("  the second again: ", ask(two, "/mark"), " ", ask(two, "/list"));
    http::hangup(one);
    http::hangup(three);
    http::hangup(silent);
    http::hangup(more);
    http::hangup(last);
    sleep_ms(200);
    // In each slot but the second's, one of them the first's, a mark of its
    // own, which ends with its next head.
    var next: http::Socket[>..] = [];
    for i in 3 {
        next.push(dial(port));
        print("  one in a slot used before: ", ask(next[i], "/mark"), " ", ask(two, "/list"));
        print("    once more: ", ask(two, "/list"), " ", ask(next[i], "/list"));
    }
    for &s in next { http::hangup(s); }
    http::hangup(two);
}

fn main() {
    let port = check::ports(3);
    let kinds = check::loops();
    var ids: i64[>..] = [];
    for kind, i: i32 in kinds {
        let cfg = http::Config { address: "127.0.0.1", port: port + i, workers: 1, max_conns: 4, max_trusted: 2,
                                 head_first: true, request_ms: 30000, body_ms: 30000, .. };
        ids.push(thread_spawn(worker, cfg, kind));
    }
    for kind, i: i32 in kinds {
        print(["serve_epoll", "serve", "serve, emulated"][kind]);
        run(port + i);
    }
    http::stop();
    for id in ids { thread_wait(id); }
}
