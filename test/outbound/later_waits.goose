// Waits on serve and serve_epoll, which later books when it's called: no room to wait, on a
// loop with no box or one whose max_waiting is taken, is known in the call;
// a handler that ignores it and waits again isn't called again and again; a
// time limit passes, again after a wait made at TIMEOUT. later_reply's
// address: a wake meanwhile comes to the exchange as WAKE and the reply as
// REPLY, and a reply that comes too late, queued before a newer wait or sent
// after TIMEOUT, reaches no later wait. serve listens on TCP loopback, so its
// part runs on IOCP, and serve_epoll, which Windows lacks, on Unix sockets in
// TMPDIR.
import std;
import os;
import http from "../../";
import check from "../";

// /again waits twice, the second time from its first TIMEOUT; /long waits
// 300 ms, holding a worker's one waiting exchange. /ignore and /ignore-open
// wait, and answer nothing when they find no room; /calls answers how many
// calls those got. /reply and /late wait for replies (later_reply).
struct St { waits: i64 = 0, reply: http::MailAddress = http::MailAddress { .. }, log: u8[..96] = "", since: i64 = 0 }

// The handler's calls for /ignore and /ignore-open, on this worker, and its
// /long requests.
var calls = 0;
var longs = 0;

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
    } else if ev.kind == http::REQUEST && ev.req.target == "/longs" {
        http::respond(out, 200, "text/plain", str(longs));
    } else if ev.kind == http::REQUEST {
        if ev.req.target == "/long" { longs++; }
        st.waits = if ev.req.target == "/again" { 2 } else { 1 };
        http::later(out, if ev.req.target == "/long" { 1000 } else { 20 });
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
// wait_on kept the limit, neither early nor late. A busy machine gets fewer in
// than an idle one's thousands.
fn at_limit(st: St&, out: http::Reply, since: i64) {
    let ms = (http::timer_clock() - since) / 1000;
    format(st.log, "after many wakes: ", st.waits > 10, ", at the limit: ", ms >= 100 && ms < 1000);
    http::respond(out, 200, "text/plain", st.log);
}

thread_fn worker(cfg: http::Config, epoll: bool) {
    let e = if epoll { http::serve_epoll(cfg, St { .. }) { ev, st, out => handle(ev, st, out); } }
            else { http::serve(cfg, St { .. }) { ev, st, out => handle(ev, st, out); } };
    http::report(e);
}

// Where a loop listens.
struct At { address: u8[..160] = "127.0.0.1", port: i32 = 0 }

thread_fn long_get(name: u8[..48], at: At) { get(name, at, "/long"); }

// A connection to the loop at at, once it listens.
fn dial(at: At) -> http::Socket {
    for i in 500 {
        let c, e = http::connect(at.address, at.port, 1000);
        if e.code == 0 { return c; }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
}

// The status and body of a request for path to the loop at at, which a close
// may cut short.
fn answer(at: At, path: const u8[:]) -> u8[>..] {
    let s = dial(at);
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
    return str(got[9..12], " ", got[head + 4..]);
}

fn get(name: const u8[:], at: At, path: const u8[:] = "/") { print("  ", name, ": ", answer(at, path)); }

// An upload answered while its wait takes the body, then a request that waits
// on the same loop: the upload's connection is closing, its client still
// there, and the one waiting exchange is free.
fn after_upload(name: const u8[:], at: At) {
    let s = dial(at);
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
    get(name, at);
    http::hangup(s);
}

// The i-th of a loop's three workers' place: serve's on a port, and
// serve_epoll's on a Unix socket.
fn place(epoll: bool, port: i32, i: i64) -> At {
    var at = At { port: port + i as i32, .. };
    if epoll {
        var dir: u8[>..] = [];
        at.port = 0;
        at.address.clear();
        if env("TMPDIR", dir) && dir.len > 0 { format(at.address, "unix:", dir, "/lw", i, ".sock"); }
        else { format(at.address, "unix:lw", i, ".sock"); }
    }
    return at;
}

fn main() {
    let port = check::ports(3);
    var w: i64[>..] = [];
    // The emulated ring, the third of them, shares serve's code for a wait.
    let kinds = check::loops();
    for kind in kinds {
        if kind == 2 { continue; }
        for i in 3 {
            let at = place(kind == 0, port, i);
            var cfg = http::Config { address: at.address, port: at.port, workers: 1, .. };
            if i > 0 {
                cfg.mail_slots = 16;
                cfg.max_waiting = if i == 1 { 16 } else { 1 };
            }
            w.push(thread_spawn(worker, cfg, kind == 0));
        }
    }
    for kind in kinds {
        if kind == 2 { continue; }
        print(if kind == 0 { "serve_epoll" } else { "serve" });
        let none = place(kind == 0, port, 0);
        let some = place(kind == 0, port, 1);
        let one = place(kind == 0, port, 2);
        get("no box", none);
        get("no box, ignored", none, "/ignore");
        get("no box, ignored while open", none, "/ignore-open");
        get("no box, calls", none, "/calls");
        get("a timer", some);
        get("twice", some, "/again");
        get("a wake during a reply wait", some, "/reply");
        get("replies too late", some, "/late");
        get("wakes while it waits", some, "/wakes");
        get("mails itself while it waits", some, "/sends");
        full("max_waiting taken", one);
        after_upload("after an upload", one);
    }
    http::stop();
    for t in w { thread_wait(t); }
}

// A request to a loop whose one waiting exchange /long holds.
fn full(name: const u8[:], at: At) {
    var n: u8[..48] = "";
    n.append(name);
    n.append(", long");
    let t = thread_spawn(long_get, n, at);
    for i in 5000 {
        guard answer(at, "/longs") == "200 0" else { break; }
        sleep_ms(1);
    }
    get(name, at);
    thread_wait(t);
}
