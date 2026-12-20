// later_waits's checks on serve_epoll. With outbound_loop's setup: the loops
// listen on Unix sockets in TMPDIR.
import std;
import os;
import http from "../../";

fn unix_address(name: const u8[:]) -> u8[>..] {
    var dir: u8[>..] = [];
    var a:   u8[>..] = [];
    if env("TMPDIR", dir) && dir.len > 0 { format(a, "unix:", dir, "/", name); }
    else { format(a, "unix:", name); }
    return a;
}

// /again waits twice, the second time from its first TIMEOUT; /long waits
// 300 ms, holding a worker's one waiting exchange. /ignore and /ignore-open
// wait, and answer nothing when they find no room; /calls answers how many
// calls those got. /reply and /late wait for replies (later_reply).
struct St { waits: i64 = 0, reply: http::MailAddress = http::MailAddress { .. }, log: u8[..96] = "", since: i64 = 0 }

// The handler's calls for /ignore and /ignore-open, on this worker.
var calls = 0;

fn sent(r: i32) -> const u8[:] { if r == http::SENT { "SENT" } else if r == http::STALE { "STALE" } else { "other" } }

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST && ev.req.method == "POST" {
        http::later(out, 60000);
        http::take_input(out);
    } else if ev.kind == http::END {
        http::respond(out, 200, "text/plain", "early");
    } else if ev.kind == http::REQUEST && ev.req.target == "/calls" {
        http::respond(out, 200, "text/plain", str(calls));
        calls = 0;
    } else if ev.kind == http::REQUEST && ev.req.target == "/ignore-open" {
        calls++;
        st.waits = -1;
        http::begin(out, 200, -1);
        http::send(out, "");
        http::later(out, 20);
    } else if ev.kind == http::MORE && st.waits == -1 {
        calls++;
        http::later(out, 20);
    } else if ev.kind == http::REQUEST && ev.req.target == "/ignore" {
        calls++;
        http::later(out, 20);
    } else if ev.kind == http::REQUEST && ev.req.target == "/reply" {
        st.reply = http::later_reply(out, 2000);
        assert(http::wake(out.stream.later, 7) == http::SENT);
    } else if ev.kind == http::REQUEST && ev.req.target == "/wakes" {
        st.since = http::timer_clock();
        http::later(out, 100);
        http::wake(out.stream.later, 0);
    } else if ev.kind == http::REQUEST && ev.req.target == "/sends" {
        // As /wakes, but by mail, which the loop takes before its timers.
        st.since = -http::timer_clock();
        http::later(out, 100);
        assert(http::mail_send(out.stream.later, 0, "") == http::SENT);
    } else if ev.kind == http::WAKE && st.since < 0 {
        st.waits++;
        http::wait_on(out);
        if out.stream.waiting {
            assert(http::mail_send(out.stream.later, 0, "") == http::SENT);
            return;
        }
        // The limit passed before the TIMEOUT came: wait_on found no room.
        at_limit(st, out, -st.since);
    } else if ev.kind == http::WAKE && st.since > 0 {
        st.waits++;
        http::wait_on(out);
        if out.stream.waiting { http::wake(out.stream.later, 0); } else { at_limit(st, out, st.since); }
    } else if ev.kind == http::TIMEOUT && st.since < 0 {
        at_limit(st, out, -st.since);
    } else if ev.kind == http::TIMEOUT && st.since > 0 {
        at_limit(st, out, st.since);
    } else if ev.kind == http::REQUEST && ev.req.target == "/late" {
        let first = http::later_reply(out, 2000);
        assert(http::mail_send(first, 1, "old") == http::SENT);
        let second = http::later_reply(out, 2000);
        format(st.log, "first after second: ", sent(http::mail_send(first, 1, "older")));
        assert(http::mail_send(second, 2, "new") == http::SENT);
    } else if ev.kind == http::REQUEST {
        st.waits = if ev.req.target == "/again" { 2 } else { 1 };
        http::later(out, if ev.req.target == "/long" { 300 } else { 20 });
        if !out.stream.waiting { http::respond(out, 200, "text/plain", "no room"); }
    } else if ev.kind == http::WAKE {
        format(st.log, "WAKE ", ev.tag);
        assert(http::mail_send(st.reply, 9, "reply") == http::SENT);
        // The rest of the limit, which the WAKE didn't end.
        let t = out.stream.timer;
        let at = http::wait_timers.cells[t.slot].at;
        http::wait_on(out);
        if out.stream.waiting && out.stream.timer.slot == t.slot && http::wait_timers.cells[t.slot].at == at {
            st.log.append(", waits on");
        }
    } else if ev.kind == http::REPLY && st.log.len > 0 && st.log[0] == 'W' {
        format(st.log, ", REPLY ", ev.tag, " ", ev.data);
        http::respond(out, 200, "text/plain", st.log);
    } else if ev.kind == http::REPLY {
        format(st.log, ", REPLY ", ev.tag, " ", ev.data);
        st.reply = http::later_reply(out, 20);
    } else if ev.kind == http::TIMEOUT && st.reply.box.slot >= 0 {
        // /late's: its reply is too late now, and doesn't reach the next wait.
        format(st.log, ", after TIMEOUT: ", sent(http::mail_send(st.reply, 3, "late")));
        st.reply = http::MailAddress { .. };
        http::later(out, 20);
    } else if ev.kind == http::TIMEOUT && st.log.len > 0 {
        st.log.append(", waited");
        http::respond(out, 200, "text/plain", st.log);
    } else if ev.kind == http::TIMEOUT {
        st.waits--;
        if st.waits > 0 {
            http::later(out, 20);
            if !out.stream.waiting { http::respond(out, 200, "text/plain", "no room again"); }
            return;
        }
        http::respond(out, 200, "text/plain", "waited");
    }
}

// /wakes' and /sends' answer, at the end of a wait that began at since: each
// wait_on kept the limit, neither early nor late.
fn at_limit(st: St&, out: http::Reply, since: i64) {
    let ms = (http::timer_clock() - since) / 1000;
    format(st.log, "after many wakes: ", st.waits > 100, ", at the limit: ", ms >= 100 && ms < 1000);
    http::respond(out, 200, "text/plain", st.log);
}

thread_fn epoll_worker(cfg: http::Config) {
    http::report(http::serve_epoll(cfg, St { .. }) { ev, st, out => handle(ev, st, out); });
}

thread_fn long_get(name: u8[..48], address: u8[..128]) { get(name, address, "/long"); }

// A request for path to the loop at address, and its status and body, which
// a close may cut short.
fn get(name: const u8[:], address: const u8[:], path: const u8[:] = "/") {
    var s = http::Socket { .. };
    for i in 500 {
        let c, e = http::connect(address, 0, 1000);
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
    assert(head > 12);
    print(name, ": ", got[9..12], " ", got[head + 4..]);
}

// An upload answered while its wait takes the body, then a request that waits
// on the same loop: the upload's connection is closing, its client still
// there, and the one waiting exchange is free.
fn after_upload(name: const u8[:], address: const u8[:]) {
    let s, e = http::connect(address, 0, 1000);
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
    get(name, address);
    http::hangup(s);
}

fn main() {
    let a = unix_address("lw1.sock");
    let b = unix_address("lw2.sock");
    let e = unix_address("lw3.sock");
    let w = [
        thread_spawn(epoll_worker, http::Config { address: a, workers: 1, .. }),
        thread_spawn(epoll_worker, http::Config { address: b, workers: 1, mail_slots: 16, max_waiting: 16, .. }),
        thread_spawn(epoll_worker, http::Config { address: e, workers: 1, mail_slots: 16, max_waiting: 1, .. }),
    ];
    get("epoll, no box", a);
    get("epoll, no box, ignored", a, "/ignore");
    get("epoll, no box, ignored while open", a, "/ignore-open");
    get("epoll, no box, calls", a, "/calls");
    get("epoll, a timer", b);
    get("epoll, twice", b, "/again");
    get("epoll, a wake during a reply wait", b, "/reply");
    get("epoll, replies too late", b, "/late");
    get("epoll, wakes while it waits", b, "/wakes");
    get("epoll, mails itself while it waits", b, "/sends");
    full("epoll, max_waiting taken", e);
    after_upload("epoll, after an upload", e);
    http::stop();
    for t in w { thread_wait(t); }
}

// A request to a loop whose one waiting exchange /long holds.
fn full(name: const u8[:], address: const u8[:]) {
    var n: u8[..48] = "";
    n.append(name);
    n.append(", long");
    var at: u8[..128] = "";
    at.append(address);
    let t = thread_spawn(long_get, n, at);
    sleep_ms(100);
    get(name, address);
    thread_wait(t);
}
