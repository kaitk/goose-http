// The worker's own address and local wakes. STARTED, before any other
// event, mails the worker's address, and any event before it is printed;
// /wait waits; /ping mails it from its own thread, and /far from another
// thread, and the WORKER call that follows wakes every exchange that waits,
// with the message's tag, through http::wake. STARTED and WORKER print
// http::open_connections(). LOOP picks the loop: epoll,
// uring (io_uring, required), emulated, or serve's own choice otherwise.
import std;
import os;
import http from "../../";

struct State { n: i64 = 0 }

// The worker's waiting exchanges, for its WORKER calls to wake: those from
// woken on.
var waiters: http::MailAddress[>..] = [];
var woken:   i64                    = 0;
var starts:  i64                    = 0;

thread_fn far(to: http::MailAddress) {
    while http::mail_send(to, 9, "hi") == http::FULL { sleep_ms(1); }
}

fn handle(ev: http::Event, state: State&, out: http::Reply) {
    if ev.kind == http::STARTED {
        starts++;
        assert(ev.tag == 0 && ev.data.len == 0);
        let to = http::worker_address();
        let sent = http::mail_send(to, 5, "hi");
        print(str("address ", to.box.slot, " ", to.box.gen));
        print(str("started ", starts, ": ", if sent == http::SENT { "sent" } else { "refused" }, ", ",
                  http::open_connections(), " open"));
    } else if starts != 1 {
        print(str("kind ", ev.kind, " before STARTED"));
        if ev.kind == http::REQUEST { http::respond(out, 500, "text/plain", "not started"); }
    } else if ev.kind == http::WORKER {
        assert(ev.data == "hi");
        var woke = 0;
        var stale = 0;
        for to in waiters[woken..] {
            let sent = http::wake(to, ev.tag);
            if sent == http::SENT { woke++; } else { assert(sent == http::STALE); stale++; }
        }
        woken = waiters.len;
        print(str("tag ", ev.tag, ": woke ", woke, ", stale ", stale, ", ", http::open_connections(), " open"));
    } else if ev.kind == http::REQUEST && ev.req.target == "/wait" {
        waiters.push(http::later(out, 5000));
    } else if ev.kind == http::REQUEST && ev.req.target == "/ping" {
        // Known only at WORKER and STARTED.
        assert(http::open_connections() == -1);
        let sent = http::mail_send(http::worker_address(), 7, "hi");
        http::respond(out, 200, "text/plain", if sent == http::SENT { "sent" } else { "refused" });
    } else if ev.kind == http::REQUEST && ev.req.target == "/far" {
        thread_spawn(far, http::worker_address());
        http::respond(out, 200, "text/plain", "sent");
    } else if ev.kind == http::WAKE {
        // A wake carries no bytes.
        assert(ev.data.len == 0);
        http::respond(out, 200, "text/plain", str("woken ", ev.tag));
    } else if ev.kind == http::TIMEOUT {
        http::respond(out, 504, "text/plain", "timeout");
    }
}

thread_fn worker(cfg: http::Config) {
    var name: u8[>..] = [];
    let error = if env("LOOP", name) && name == "epoll" {
        http::serve_epoll(cfg, State { .. }) { ev, state, out => handle(ev, state, out); }
    } else {
        var ring = cfg;
        ring.require_ring = name == "uring";
        ring.emulate_ring = name == "emulated";
        http::serve(ring, State { .. }) { ev, state, out => handle(ev, state, out); }
    };
    http::report(error);
}

fn main() {
    var name: u8[>..] = [];
    if env("LOOP", name) && name == "uring" && http::ring_probe() != 0 {
        print("no io_uring here");
        return;
    }
    http::exit_on_error(http::stop_on_signals());
    let port: i32 = if name == "uring" { 27894 } else if name == "emulated" { 27893 } else { 27892 };
    // WORKERS=2 and MAIL=off only check STARTED: the wakes need one worker
    // with a box.
    var v: u8[>..] = [];
    let workers = if env("WORKERS", v) && v == "2" { 2 } else { 1 };
    let slots: i32 = if env("MAIL", v) && v == "off" { 0 } else { 16 };
    http::run(http::Config { address: "127.0.0.1", port: port, workers: workers, max_conns: 16,
                             mail_slots: slots, max_waiting: 16, .. }, worker);
}
