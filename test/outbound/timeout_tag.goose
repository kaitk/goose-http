// TIMEOUT's tag on serve: NO_ROOM for an exchange that found no room to wait,
// a loop with no box or one whose max_waiting is taken, and 0 for one whose
// time limit passed, again after a wait made at TIMEOUT. timeout_tag_epoll
// checks serve_epoll. The loops listen on TCP loopback, so this runs on IOCP.
import std;
import http from "../../";

// /again waits twice, the second time from its first TIMEOUT; /long waits
// 300 ms, holding a worker's one waiting exchange.
struct St { waits: i64 = 0, tags: u8[..16] = "" }

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST && ev.req.method == "POST" {
        http::later(out, 60000);
        http::take_input(out);
    } else if ev.kind == http::END {
        http::respond(out, 200, "text/plain", "early");
    } else if ev.kind == http::REQUEST {
        st.waits = if ev.req.target == "/again" { 2 } else { 1 };
        st.tags.clear();
        http::later(out, if ev.req.target == "/long" { 300 } else { 20 });
    } else if ev.kind == http::TIMEOUT {
        if st.tags.len > 0 { st.tags.push(' '); }
        format(st.tags, ev.tag);
        st.waits--;
        if st.waits > 0 {
            http::later(out, 20);
            return;
        }
        var body: u8[>..] = [];
        format(body, if ev.tag == http::NO_ROOM { "no room" } else { "waited" }, " ", st.tags);
        http::respond(out, 200, "text/plain", body);
    }
}

thread_fn ring_worker(cfg: http::Config) {
    http::report(http::serve(cfg, St { .. }) { ev, st, out => handle(ev, st, out); });
}

thread_fn long_get(name: u8[..32], port: i32) { get(name, port, "/long"); }

// A request for path to the loop on port, and its body.
fn get(name: const u8[:], port: i32, path: const u8[:] = "/") {
    var s = http::Socket { .. };
    for i in 500 {
        let c, e = http::connect("127.0.0.1", port, 1000);
        if e.code == 0 { s = c; break; }
        sleep_ms(10);
    }
    assert(s.fd >= 0);
    var req: u8[>..] = [];
    format(req, "GET ", path, " HTTP/1.1\r\nHost: test\r\nConnection: close\r\n\r\n");
    assert(http::send_all(s, req, 5000).code == 0);
    var got: u8[>..]  = [];
    var buf: u8[4096] = [0; 4096];
    loop {
        let n = http::recv(s, buf, 10000);
        assert(n >= 0);
        if n == 0 { break; }
        got.append(buf[..n]);
    }
    http::hangup(s);
    let head = find(got, "\r\n\r\n");
    assert(head > 0);
    print(name, ": ", got[head + 4..]);
}

// An upload answered while its wait takes the body, then a request that waits
// on the same loop: the upload's connection is closing, its client still
// there, and the one waiting exchange is free.
fn after_upload(name: const u8[:], port: i32) {
    let s, e = http::connect("127.0.0.1", port, 1000);
    assert(e.code == 0);
    // Longer than the read buffer, so that it comes in pieces.
    var body: u8[>..] = [];
    body.resize(40000, 'x');
    assert(http::send_all(s, "POST / HTTP/1.1\r\nHost: test\r\nConnection: close\r\nContent-Length: 40000\r\n\r\n", 5000).code == 0);
    sleep_ms(50);
    assert(http::send_all(s, body, 5000).code == 0);
    var got: u8[>..]  = [];
    var buf: u8[4096] = [0; 4096];
    while !ends_with(got, "early") {
        let n = http::recv(s, buf, 10000);
        assert(n > 0);
        got.append(buf[..n]);
    }
    get(name, port);
    http::hangup(s);
}

fn main() {
    // Ports of its own, as the runner runs tests in parallel, below the ephemeral
    // ports (32768 up), where another test's client blocks the bind.
    let p = 20000 + (random_seed() % 9000) as i32;
    let w = [
        thread_spawn(ring_worker, http::Config { address: "127.0.0.1", port: p, workers: 1, .. }),
        thread_spawn(ring_worker, http::Config { address: "127.0.0.1", port: p + 1, workers: 1, mail_slots: 16, max_waiting: 16, .. }),
        thread_spawn(ring_worker, http::Config { address: "127.0.0.1", port: p + 2, workers: 1, mail_slots: 16, max_waiting: 1, .. }),
    ];
    get("serve, no box", p);
    get("serve, a timer", p + 1);
    get("serve, twice", p + 1, "/again");
    full("serve, max_waiting taken", p + 2);
    after_upload("serve, after an upload", p + 2);
    http::stop();
    for t in w { thread_wait(t); }
}

// A request to a loop whose one waiting exchange /long holds.
fn full(name: const u8[:], port: i32) {
    var n: u8[..32] = "";
    n.append(name[..min(name.len, 26)]);
    n.append(", long");
    let t = thread_spawn(long_get, n, port);
    sleep_ms(100);
    get(name, port);
    thread_wait(t);
}
