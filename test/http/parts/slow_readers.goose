// A large response handed over in one piece, on both loops, to clients that
// take several times write_ms to read it: they get every byte, as its parts
// count as progress. One that takes nothing is closed.
// Windows lacks serve_epoll.
namespace slow_readers;

import std;
import http from "../../../";
import check from "../../";
import http.shared;

let WRITE_MS = 2000;
// More than a socket's buffers take, at a rate that leaves most of it in the
// loop past write_ms and the sweep's second, and that frees a full send
// buffer's third, which the kernel waits for, well within write_ms.
let SIZE = 20 << 20;
let RATE = 3 << 20;

fn handle(req: http::Request, body: const u8[:], out: http::Reply, blob: http::Shared) {
    if req.target == "/shared" {
        http::upgrade(out, "bytes");
        assert(http::send_shared(out, blob, 0, SIZE));
        http::end(out);
        return;
    }
    var b: u8[>..] = [];
    b.resize(SIZE, 'x');
    http::respond(out, 200, "text/plain", b);
}

thread_fn on_ring(cfg: http::Config, blob: http::Shared) {
    http::exit_on_error(http::serve(cfg) { req, body, out => handle(req, body, out, blob); });
}

thread_fn on_epoll(cfg: http::Config, blob: http::Shared) {
    http::exit_on_error(http::serve_epoll(cfg) { req, body, out => handle(req, body, out, blob); });
}

// A client, the body bytes it has, and whether the server closed on it.
struct Client { s: http::Socket, got: i64 = 0, closed: bool = false }

fn get(port: i32, path: const u8[:]) -> Client {
    for i in 500 {
        let s, e = http::connect("127.0.0.1", port, 1000);
        if e.code == 0 {
            assert(http::send_all(s, str("GET ", path, " HTTP/1.1\r\nHost: x\r\n\r\n"), 1000).code == 0);
            return Client { s: s, .. };
        }
        sleep_ms(10);
    }
    assert(false);
    return Client { s: http::Socket { .. }, .. };
}

// Reads until c has due bytes of the body, waits ms for more, or is closed.
fn read(c: Client&, buf: u8[:], due: i64, ms: i64) {
    while !c.closed && c.got < due {
        let n = http::recv(c.s, buf, ms);
        if n == -http::ETIMEDOUT { return; }
        if n <= 0 {
            c.closed = true;
            return;
        }
        // The head comes whole in the first bytes, over loopback.
        c.got += if c.got > 0 { n } else { n - find(buf[..n], "\r\n\r\n") - 4 };
    }
}

fn verdict(c: const Client&) -> u8[>..] {
    return if c.got == SIZE { str("every byte") } else if c.closed { str("closed early") } else { str("open, short") };
}

thread_fn run(by: i64) {
    var bytes: u8[>..] = [];
    bytes.resize(SIZE, 's');
    let blob, e = http::shared_put(bytes, 1);
    assert(e == 0);
    let port = check::ports(2);
    let cfg = http::Config { address: "127.0.0.1", port: port, workers: 1, write_ms: WRITE_MS, .. };
    var other = cfg;
    other.port = port + 1;
    let a = thread_spawn(on_epoll, cfg, blob);
    let b = thread_spawn(on_ring, other, blob);
    // For each loop, a reader of each response, and a client that doesn't read.
    var clients: Client[>..] = [];
    for k in 2 {
        clients.push(get(port + k as i32, "/copied"));
        clients.push(get(port + k as i32, "/shared"));
        clients.push(get(port + k as i32, "/copied"));
    }
    var buf: u8[65536] = [0; 65536];
    let start = http::net_clock_ms();
    let run_ms = SIZE * 1000 / RATE + 1000;
    while http::net_clock_ms() - start < run_ms {
        sleep_ms(20);
        let due = min((http::net_clock_ms() - start) * RATE / 1000, SIZE);
        for &c, i in clients { if i % 3 != 2 { read(c, buf, due, 0); } }
    }
    let names = ["serve_epoll", "serve"];
    for name, k in names {
        // What its socket's buffers took, and then the close.
        read(clients[k * 3 + 2], buf, SIZE, 2000);
        check::say(str(name, ": a slow reader: ", verdict(clients[k * 3]), "; of shared bytes: ", verdict(clients[k * 3 + 1]),
              "; one that doesn't read: ", verdict(clients[k * 3 + 2])));
    }
    for &c in clients { http::hangup(c.s); }
    // The test stops both parts' loops.
    check::said(by);
    thread_wait(a);
    thread_wait(b);
}
