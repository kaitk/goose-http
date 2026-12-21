// A response that hands a file to the loop (send_file) and waits for the
// rest of its body: the reply, which comes while the client isn't reading
// and the socket hasn't taken the file, reaches the handler once the file
// has gone, and its bytes follow the file's. So does a TIMEOUT. On both
// loops; serve's ring takes the file at once.
// Windows lacks serve_epoll.
import std;
import http from "../../";

let MIB: i64 = 1048576;
let NAME = "test_file_wait.tmp";
let TAIL = "tail!";

fn handle(ev: http::Event, st: bool&, out: http::Reply) {
    if ev.kind == http::REQUEST {
        let f, status = http::open_file(NAME);
        assert(status == 200);
        http::begin(out, 200, f.size + TAIL.len);
        var file = http::FileBody { fd: f.fd, off: 0, left: f.size };
        assert(!http::send_file(out, file));
        if ev.req.target == "/reply" {
            let to = http::later_reply(out, 5000);
            assert(out.stream.waiting && http::mail_send(to, 7, TAIL) == http::SENT);
        } else {
            http::later(out, 50);
            assert(out.stream.waiting);
        }
    } else if (ev.kind == http::REPLY && ev.tag == 7 && ev.data == TAIL) || ev.kind == http::TIMEOUT {
        http::send(out, TAIL);
        http::end(out);
    }
}

thread_fn on_ring(cfg: http::Config) {
    let e = http::serve(cfg, false) { ev, st, out => handle(ev, st, out); };
    if e.code != 0 { http::report(e); }
}

thread_fn on_epoll(cfg: http::Config) {
    let e = http::serve_epoll(cfg, false) { ev, st, out => handle(ev, st, out); };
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

// What a client that reads only after 300 ms gets for target: the whole
// response, the reply after the file, or how far it got.
fn get(port: i32, target: const u8[:], size: i64) -> u8[>..] {
    var s = dial(port);
    assert(http::send_all(s, str("GET ", target, " HTTP/1.1\r\nHost: x\r\n\r\n"), 1000).code == 0);
    sleep_ms(300);
    var got: u8[>..]   = [];
    var buf: u8[65536] = [0; 65536];
    var head = -1;
    let until = http::net_clock_ms() + 10000;
    while http::net_clock_ms() < until && (head < 0 || got.len < head + size + TAIL.len) {
        let n = http::recv(s, buf, 1000);
        if n == -http::EAGAIN || n == -http::ETIMEDOUT || n == -http::EINTR { continue; }
        if n <= 0 { break; }
        got.append(buf[..n]);
        if head < 0 && find(got, "\r\n\r\n") >= 0 { head = find(got, "\r\n\r\n") + 4; }
    }
    http::hangup(s);
    guard head > 0 && got.len == head + size + TAIL.len else { return str(got.len, " bytes"); }
    return if ends_with(got, TAIL) { str("the file, then ", TAIL) } else { str("the wrong bytes") };
}

fn run(name: const u8[:], epoll: bool, size: i64) {
    // Below the ephemeral ports (32768 up), where another test's client blocks the bind.
    let port = 20000 + (random_seed() % 9000) as i32;
    let cfg = http::Config { address: "127.0.0.1", port: port, workers: 1, mail_slots: 8, max_waiting: 8, .. };
    let w = if epoll { thread_spawn(on_epoll, cfg) } else { thread_spawn(on_ring, cfg) };
    print(name, ", a reply: ", get(port, "/reply", size));
    print(name, ", a timeout: ", get(port, "/timeout", size));
    http::stop();
    thread_wait(w);
}

fn main() {
    var data: u8[>..] = [];
    data.resize(16 * MIB, 'f');
    assert(write_file(NAME, data));
    defer assert(delete_file(NAME));
    run("serve_epoll", true, data.len);
    run("serve", false, data.len);
}
