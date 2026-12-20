// Clients that close, or shut their side, while their exchanges wait on
// serve's ring for upstream sockets that then become readable: the loop
// disarms those sockets at CLOSED, so only the exchanges still open wake,
// and the next exchanges in the same slots, on sockets that stay quiet, time
// out rather than wake. The handler keeps a closed exchange's socket open,
// so its readiness still comes. On io_uring, then on its emulation.
import std;
import http from "../../";

let M = 60;

// Takes M upstream connections on lfd, then a control connection on cfd,
// which it tells "a" once they're all in and then reads: g writes to every
// upstream taken so far, and takes M more, and q closes them all and ends.
thread_fn backend(lfd: i32, cfd: i32) {
    var ups: i32[>..] = [];
    var buf: u8[16]   = [0; 16];
    loop {
        for i in M {
            let fd = http::net_accept(lfd, 0);
            assert(fd >= 0);
            ups.push(fd);
        }
        let c = http::net_accept(cfd, 0);
        assert(c >= 0);
        assert(http::net_send(c, "a") == 1);
        let n = http::net_recv(c, buf);
        assert(n == 1);
        http::net_close(c);
        if buf[0] == 'q' { break; }
        for fd in ups { assert(http::net_send(fd, "x") == 1); }
    }
    for fd in ups { http::net_close(fd); }
}

struct St { up: http::Socket = http::Socket { .. } }

// The upstream sockets of exchanges that closed, kept open.
var kept: http::Socket[>..] = [];

fn handle(ev: http::Event, st: St&, out: http::Reply, port: i32) {
    if ev.kind == http::REQUEST {
        let s, e = http::connect("127.0.0.1", port, 5000);
        assert(e.code == 0);
        st.up = s;
        let w = http::wait_socket(out, st.up, http::READABLE, if ev.req.target == "/quiet" { 300 } else { 10000 });
        assert(w.code == 0);
    } else if ev.kind == http::WAKE || ev.kind == http::TIMEOUT {
        http::hangup(st.up);
        http::respond(out, 200, "text/plain", if ev.kind == http::WAKE { "ready" } else { "timeout" });
    } else if ev.kind == http::CLOSED {
        kept.push(st.up);
    }
}

thread_fn ring_worker(cfg: http::Config, port: i32) {
    http::report(http::serve(cfg, St { .. }) { ev, st, out => handle(ev, st, out, port); });
    for i in kept.len { http::hangup(kept[i]); }
}

fn connect_to(port: i32) -> http::Socket {
    for i in 500 {
        let c, e = http::connect("127.0.0.1", port, 1000);
        if e.code == 0 { return c; }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
}

fn ask(s: http::Socket, path: const u8[:]) {
    var req: u8[>..] = [];
    format(req, "GET ", path, " HTTP/1.1\r\nHost: test\r\n\r\n");
    assert(http::send_all(s, req, 5000).code == 0);
}

// What comes on s until its body's end, or its close: the body, or "closed"
// for nothing at all.
fn answer(s: http::Socket) -> u8[>..] {
    var got: u8[>..]  = [];
    var buf: u8[4096] = [0; 4096];
    while !ends_with(got, "ready") && !ends_with(got, "timeout") {
        let n = http::recv(s, buf, 10000);
        if n <= 0 { break; }
        got.append(buf[..n]);
    }
    if got.len == 0 { return "closed"; }
    guard starts_with(got, "HTTP/1.1 200") else { return got; }
    return if ends_with(got, "ready") { "ready" } else { "timeout" };
}

// The control connection's "a": the backend has taken M upstreams.
fn control(port: i32) -> http::Socket {
    let c = connect_to(port);
    var buf: u8[4] = [0; 4];
    assert(http::recv(c, buf, 10000) == 1 && buf[0] == 'a');
    return c;
}

struct Tally { ready: i64 = 0, timeout: i64 = 0, closed: i64 = 0 }

fn count(t: Tally&, g: const u8[:]) {
    if g == "ready" { t.ready++; } else if g == "timeout" { t.timeout++; } else if g == "closed" { t.closed++; }
    else { print("unexpected: ", g); }
}

fn show(name: const u8[:], t: Tally) {
    print(name, ": ", t.ready, " ready, ", t.timeout, " timed out, ", t.closed, " closed");
}

fn run(name: const u8[:], port: i32, ctl: i32) {
    var cs: http::Socket[>..] = [];
    for i in M {
        cs.push(connect_to(port));
        ask(cs[i], "/wait");
    }
    var c = control(ctl);
    // A third close, a third shut their side, and a third wait on. The loop
    // sees each end before the backend writes.
    for i in M / 3 { http::hangup(cs[i]); }
    for i in M / 3..2 * M / 3 { assert(http::net_shutdown(cs[i].fd, 1) == 0); }
    sleep_ms(500);
    assert(http::send_all(c, "g", 5000).code == 0);
    http::hangup(c);
    var t = Tally { .. };
    for i in M / 3..M { count(t, answer(cs[i])); }
    show(name, t);
    for i in M / 3..M { http::hangup(cs[i]); }

    // The slots again, on sockets that stay quiet.
    cs.clear();
    for i in M {
        cs.push(connect_to(port));
        ask(cs[i], "/quiet");
    }
    c = control(ctl);
    t = Tally { .. };
    for s in cs { count(t, answer(s)); }
    show("then", t);
    for i in cs.len { http::hangup(cs[i]); }
    assert(http::send_all(c, "q", 5000).code == 0);
    http::hangup(c);
}

fn main() {
    let a, ok = http::address("127.0.0.1");
    assert(ok);
    var ports: i32[2] = [0, 0];
    var ups:   i32[2] = [0, 0];
    var ctls:  i32[2] = [0, 0];
    var fds:   i32[4] = [0, 0, 0, 0];
    for k in 2 {
        fds[k] = http::net_listen(a.ip, 0, 256, 0);
        fds[k + 2] = http::net_listen(a.ip, 0, 4, 0);
        assert(fds[k] >= 0 && fds[k + 2] >= 0);
        ups[k] = http::net_port(fds[k]);
        ctls[k] = http::net_port(fds[k + 2]);
        // A port of its own, below the ephemeral ports, as ring_buffers picks
        // one.
        ports[k] = 20000 + (random_seed() % 9000) as i32;
    }
    if ports[1] == ports[0] { ports[1]++; }
    let b1 = thread_spawn(backend, fds[0], fds[2]);
    let b2 = thread_spawn(backend, fds[1], fds[3]);
    let w1 = thread_spawn(ring_worker, http::Config { address: "127.0.0.1", port: ports[0], workers: 1,
                                                      mail_slots: 64, max_waiting: 256, .. }, ups[0]);
    let w2 = thread_spawn(ring_worker, http::Config { address: "127.0.0.1", port: ports[1], workers: 1,
                                                      emulate_ring: true, mail_slots: 64, max_waiting: 256, .. },
                          ups[1]);
    run("ring", ports[0], ctls[0]);
    run("emulated", ports[1], ctls[1]);
    thread_wait(b1);
    thread_wait(b2);
    http::stop();
    thread_wait(w1);
    thread_wait(w2);
    for l in fds { http::net_close(l); }
}
