// serve_epoll with two listeners and one place: clients that wait on both get
// it in turn, so that one listener's don't keep the other's waiting until all
// of them were served.
// Windows lacks serve_epoll.
import std;
import http from "../../";
import check from "../";

let WAITING = 40;

var served = 0;

thread_fn worker(cfg: http::Config) {
    http::exit_on_error(http::serve_epoll(cfg) { req, body, out =>
        served++;
        http::respond(out, 200, "text/plain", str(served));
    });
}

thread_fn server(cfg: http::Config) { http::run(cfg, worker); }

fn ask(port: i32) -> http::Socket {
    let s, e = http::connect("127.0.0.1", port, 1000);
    assert(e.code == 0);
    assert(http::send_all(s, "GET / HTTP/1.1\r\nHost: x\r\n\r\n", 1000).code == 0);
    return s;
}

// How many requests were served with s's, or -1.
fn place(s: http::Socket) -> i64 {
    var got: u8[>..]  = [];
    var buf: u8[4096] = [0; 4096];
    loop {
        let end = find(got, "\r\n\r\n");
        if end >= 0 && got.len > end + 4 {
            let n, ok = parse_int(got[end + 4..]);
            return if ok { n } else { -1 };
        }
        let n = http::recv(s, buf, 10000);
        guard n > 0 else { return -1; }
        got.append(buf[..n]);
    }
}

fn main() {
    let port = check::ports(2);
    var cfg = http::Config { address: "127.0.0.1", port: port, workers: 1, max_conns: 1, .. };
    cfg.listeners.push(http::Listener { port: port + 1 });
    // All of them wait before the worker takes the first.
    assert(http::open_listeners(cfg).code == 0);
    var all: http::Socket[>..] = [];
    for i in WAITING { all.push(ask(port)); }
    let other = ask(port + 1);
    let thread = thread_spawn(server, cfg);
    let at = place(other);
    print("the second listener's client served among the first few: ", at > 0 && at <= 4);
    var last: i64 = 0;
    for s in all { last = max(last, place(s)); }
    print("and all of the first's: ", last == WAITING + 1);
    http::stop();
    for &s in all { http::hangup(s); }
    var o = other;
    http::hangup(o);
    thread_wait(thread);
}
