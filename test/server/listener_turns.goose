// serve_epoll with two listeners and one place: clients that wait on both get
// it in turn, so that one listener's don't keep the other's waiting until all
// of them were served. Two servers, as the worker may take the first client from
// either listener: most wait on the first listener of one, and on the second of
// the other.
// Windows lacks serve_epoll.
import std;
import http from "../../";
import check from "../";

let WAITING: i64 = 8;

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

// A server's clients: WAITING on one listener, and one on the other.
struct Line { many: http::Socket[..8] = [], other: http::Socket = http::Socket { .. } }

fn main() {
    let port = check::ports(4);
    var lines:   Line[..2] = [];
    var threads: i64[..2]  = [];
    for i in 2 {
        let at = port + 2 * i as i32;
        var cfg = http::Config { address: "127.0.0.1", port: at, workers: 1, max_conns: 1, .. };
        cfg.listeners.push(http::Listener { port: at + 1 });
        // All of them wait before the worker takes the first.
        assert(http::open_listeners(cfg).code == 0);
        var line = Line { .. };
        for k in WAITING { line.many.push(ask(at + i as i32)); }
        line.other = ask(at + 1 - i as i32);
        lines.push(line);
        threads.push(thread_spawn(server, cfg));
    }
    for &line, i in lines {
        print(if i == 0 { "most on the first listener" } else { "most on the second listener" });
        let at = place(line.other);
        print("  the other's client served among the first few: ", at > 0 && at <= 4);
        // In the order they came, with the other's among them.
        var in_turn = true;
        var want: i64 = 1;
        for s in line.many {
            if want == at { want++; }
            let got = place(s);
            if got != want { in_turn = false; }
            want++;
        }
        print("  and the rest each in turn: ", in_turn);
    }
    http::stop();
    for &line in lines {
        for &s in line.many { http::hangup(s); }
        http::hangup(line.other);
    }
    for t in threads { thread_wait(t); }
}
