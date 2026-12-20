// Exchanges that wait: a later key's liveness through start_wait, abandon,
// and answer, and an upgraded exchange that gets the client's bytes while it
// waits.
import std;
import http from "../../";
import check from "../";

let GET = "GET /plaintext HTTP/1.1\r\nHost: x\r\n\r\n";

struct WaitingConn { fd: i32, state: u8, tls: i32 = -1, x: http::Exchange<bool> }

fn test_wait_liveness() {
    let box, err = http::mail_open(2, 8, 0, 1, 44);
    assert(err.code == 0);
    var c = WaitingConn { fd: 1, state: http::OPEN, .. };
    c.x.stream.later = http::address(box, http::later_base(0) | http::later_draw());
    var out: u8[>..] = [];
    var keep = true;
    let reply = http::Reply { buf: out, common: check::COMMON, keep_alive: keep, minor: 1, head: false, stream: c.x.stream };
    let to = http::later(reply, 1000);
    assert(http::mail_live(to));
    assert(http::mail_send(to, 0, "now") == http::SENT);
    var timers = http::timer_table(0);
    // No timer: owed TIMEOUT at once, it waits and its key stays live until
    // the loop gives it.
    assert(http::start_wait(c, timers));
    assert(c.x.stream.waiting && http::mail_live(to));
    http::later(reply, 1000);
    var closed = false;
    http::abandon(c) { ev, st, out =>
        assert(ev.kind == http::CLOSED && !http::mail_live(to));
        closed = true;
    };
    assert(closed && !http::mail_live(to));
    print("start_wait and abandon: the key goes stale");
    c.x = http::Exchange<bool> { .. };
    c.x.stream.later = to;
    var input: u8[>..] = [];
    input.append(GET);
    out.clear();
    fn answer_now(ev: http::Event, st: bool&, out: http::Reply) {
        let to = http::later(out, 1000);
        assert(http::mail_live(to));
        http::respond(out, 200, "text/plain", "ready");
    }
    let nothing = http::Request { .. };
    let cfg = http::Config { .. };
    let ev = http::Event { req: nothing, .. };
    let fresh = false;
    let rest, done, full = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, ev, answer_now) { false };
    assert(done == 1 && !c.x.stream.waiting && !http::mail_live(c.x.stream.later));
    print("an answer at once: the key goes stale");
    // A reply in pieces: the key stays live through WAKE while the handler
    // waits again, and goes stale once it answers.
    c.x = http::Exchange<bool> { .. };
    c.x.stream.later = to;
    out.clear();
    fn piece_by_piece(ev: http::Event, st: bool&, out: http::Reply) {
        if ev.kind == http::WAKE { assert(http::mail_live(out.stream.later)); }
        if ev.kind == http::REQUEST || ev.data == "more" { http::later(out, 1000); }
        else { http::respond(out, 200, "text/plain", "done"); }
    }
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, ev, piece_by_piece) { false };
    let pieces = c.x.stream.later;
    assert(c.x.stream.waiting && http::mail_live(pieces));
    let more = http::Event { kind: http::WAKE, req: nothing, data: "more", .. };
    http::answer(c, input, 0, out, check::COMMON, cfg, fresh, false, 0, more, piece_by_piece) { false };
    assert(c.x.stream.waiting && http::mail_live(pieces));
    let last = http::Event { kind: http::WAKE, req: nothing, data: "last", .. };
    http::answer(c, input, 0, out, check::COMMON, cfg, fresh, false, 0, last, piece_by_piece) { false };
    assert(!c.x.stream.waiting && !http::mail_live(pieces));
    http::mail_close(box);
    print("a reply in pieces: live through WAKE, stale once answered");
}

// A waiting exchange holds back the requests pipelined behind it, but an
// upgraded one gets the client's bytes as BODY, and end stops its wait.
fn test_upgraded_wait() {
    let nothing = http::Request { .. };
    let cfg = http::Config { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let fresh = false;
    var out:   u8[>..] = [];
    var input: u8[>..] = [];

    var held = WaitingConn { fd: 1, state: http::OPEN, .. };
    input.append(GET);
    input.append(GET);
    fn wait_now(ev: http::Event, st: bool&, out: http::Reply) { http::later(out, 1000); }
    let rest, done, full = http::answer(held, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, wait_now) { false };
    assert(done == 1 && rest == GET.len && held.x.stream.waiting && out.len == 0);
    print("waiting: the pipelined request is held back");

    var c = WaitingConn { fd: 1, state: http::OPEN, .. };
    input.clear();
    input.append("GET /chat HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: echo\r\n\r\nping");
    fn echo(ev: http::Event, st: bool&, out: http::Reply) {
        if ev.kind == http::REQUEST {
            http::upgrade(out, "echo");
            http::later(out, 1000);
        } else if ev.kind == http::BODY || ev.kind == http::WAKE {
            http::send(out, ev.data);
            if ev.data == "bye" { http::end(out); }
        }
    }
    let r1, d1, f1 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, echo) { false };
    assert(r1 == 0 && d1 == 2 && c.x.stream.waiting && ends_with(out, "\r\n\r\nping"));
    input.clear();
    input.append("pong");
    out.clear();
    let r2, d2, f2 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, echo) { false };
    assert(r2 == 0 && d2 == 1 && c.x.stream.waiting && out == "pong");
    // As the loop does, before WAKE.
    c.x.stream.waiting = false;
    let reply = http::Event { kind: http::WAKE, req: nothing, data: "reply", .. };
    out.clear();
    http::answer(c, input, 0, out, check::COMMON, cfg, fresh, false, 0, reply, echo) { false };
    assert(!c.x.stream.waiting && out == "reply" && c.state == http::OPEN);
    // Waiting again, the client says goodbye: end closes, and stops the wait.
    c.x.stream.waiting = true;
    input.clear();
    input.append("bye");
    out.clear();
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, echo) { false };
    assert(!c.x.stream.waiting && out == "bye" && c.state == http::CLOSING);
    print("upgraded: ping, pong, reply, bye");
}

// An exchange that waits, then upgrades at its WAKE, as a proxy does once
// its upstream has answered 101: the bytes held while it waited, and those
// after, come as BODY.
fn test_upgrade_at_wake() {
    let nothing = http::Request { .. };
    let cfg = http::Config { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let fresh = false;
    var out:   u8[>..] = [];
    var input: u8[>..] = [];
    var c = WaitingConn { fd: 1, state: http::OPEN, .. };
    input.append("GET /chat HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: echo\r\n\r\nping");
    fn late(ev: http::Event, st: bool&, out: http::Reply) {
        if ev.kind == http::REQUEST { http::later(out, 1000); }
        else if ev.kind == http::WAKE { http::upgrade(out, "echo"); }
        else if ev.kind == http::BODY { http::send(out, ev.data); }
    }
    let r1, d1, f1 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, late) { false };
    assert(r1 == 4 && d1 == 1 && c.x.stream.waiting && out.len == 0);
    // As the loop does: the held bytes at rbuf's front, then WAKE.
    input.clear();
    input.append("ping");
    c.x.stream.waiting = false;
    let wake = http::Event { kind: http::WAKE, req: nothing, data: "101", .. };
    let r2, d2, f2 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, wake, late) { false };
    assert(r2 == 0 && starts_with(out, "HTTP/1.1 101 ") && ends_with(out, "\r\n\r\nping"));
    input.clear();
    input.append("pong");
    out.clear();
    let r3, d3, f3 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, late) { false };
    assert(r3 == 0 && d3 == 1 && out == "pong" && c.state == http::OPEN);
    print("upgraded at WAKE: held ping, then pong, as BODY");
}

// An upgraded exchange whose wait holds its client's bytes (hold_input) gets
// none while it waits, and gets them at the wait's end. The next wait, which
// doesn't ask, takes them, and its timer keeps the time it was given.
fn test_hold_input() {
    let nothing = http::Request { .. };
    let cfg = http::Config { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let fresh = false;
    var out:   u8[>..] = [];
    var input: u8[>..] = [];
    var c = WaitingConn { fd: 1, state: http::OPEN, .. };
    input.append("GET /chat HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: echo\r\n\r\n");
    fn relay(ev: http::Event, st: bool&, out: http::Reply) {
        if ev.kind == http::REQUEST { http::upgrade(out, "echo"); }
        else if ev.kind == http::BODY {
            http::send(out, ev.data);
            http::later(out, 250);
            if ev.data == "hold" { http::hold_input(out); }
        }
    }
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, relay) { false };
    input.clear();
    input.append("hold");
    out.clear();
    let r1, d1, f1 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, relay) { false };
    assert(r1 == 0 && d1 == 1 && out == "hold" && c.x.stream.waiting && c.x.stream.wait_ms == -251);
    // The held wait's timer falls due 250 ms on, as an unheld one's would.
    var timers = http::timer_table(1);
    let before = http::timer_clock();
    assert(!http::start_wait(c, timers));
    let after = http::timer_clock();
    let at, any = http::next_due(timers);
    assert(any && at >= before + 1 + 250000 && at <= after + 1 + 250000);
    input.clear();
    input.append("more");
    out.clear();
    let r2, d2, f2 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, relay) { false };
    assert(r2 == 4 && d2 == 0 && out.len == 0);
    c.x.stream.waiting = false;
    let tick = http::Event { kind: http::TIMEOUT, req: nothing, .. };
    let r3, d3, f3 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, tick, relay) { false };
    assert(r3 == 0 && d3 == 2 && out == "more" && c.x.stream.waiting && c.x.stream.wait_ms == 250);
    input.clear();
    input.append("free");
    out.clear();
    let r4, d4, f4 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, relay) { false };
    assert(r4 == 0 && d4 == 1 && out == "free");
    print("hold_input: held while waiting, then BODY at the wait's end");
}

// A wait that takes the request's body (take_input) gets its pieces and END
// while it waits, holds the next request back until its WAKE, and ends when a
// piece is refused.
fn test_take_input() {
    let nothing = http::Request { .. };
    let cfg = http::Config { max_body: 100, .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let fresh = false;
    var out:   u8[>..] = [];
    var input: u8[>..] = [];
    var log:   u8[>..] = [];
    var c = WaitingConn { fd: 1, state: http::OPEN, .. };
    fn proxy(ev: http::Event, st: bool&, out: http::Reply) {
        if ev.kind == http::REQUEST && ev.req.method == "GET" {
            http::respond(out, 200, "text/plain", "next");
        } else if ev.kind == http::REQUEST {
            http::later(out, 1000);
            http::take_input(out);
            log.append("R");
        } else if ev.kind == http::BODY {
            format(log, " B:", ev.data);
        } else if ev.kind == http::END {
            log.append(" E");
        } else if ev.kind == http::WAKE {
            http::respond(out, 200, "text/plain", "early");
        }
    }
    input.append("POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\n\r\nabc");
    let r1, d1, f1 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, proxy) { false };
    assert(r1 == 0 && d1 == 2 && c.x.stream.waiting && out.len == 0);
    input.clear();
    input.append("defghij");
    input.append(GET);
    let r2, d2, f2 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, proxy) { false };
    assert(r2 == GET.len && d2 == 2 && c.x.stream.waiting && out.len == 0);
    print("take_input: ", log);
    c.x.stream.waiting = false;
    let wake = http::Event { kind: http::WAKE, req: nothing, .. };
    let r3, d3, f3 = http::answer(c, input, r2, out, check::COMMON, cfg, fresh, false, 0, wake, proxy) { false };
    let first = find(out, "early");
    assert(r3 == 0 && d3 == 2 && first > 0 && first < find(out, "next") && ends_with(out, "next") &&
           c.state == http::OPEN);
    print("  then WAKE answers, and the next request after it");
    // A chunk too long for max_body, refused while the wait takes the body.
    var d = WaitingConn { fd: 1, state: http::OPEN, .. };
    input.clear();
    input.append("POST /up HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nffff\r\nab");
    out.clear();
    let r4, d4, f4 = http::answer(d, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, proxy) { false };
    assert(d4 == 1 && d.state == http::CLOSING && !d.x.stream.waiting && starts_with(out, "HTTP/1.1 413 "));
    print("  a refused piece ends the wait: 413, closing");
}

// A body piece answered while the wait takes the body ends the wait, and the
// loop's next start_wait gives its timer back: the one place in the table is
// free for another exchange, on a connection that stays open.
fn test_early_answer_frees_timer() {
    let nothing = http::Request { .. };
    let cfg = http::Config { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let fresh = false;
    var out:   u8[>..] = [];
    var input: u8[>..] = [];
    var timers = http::timer_table(1);
    var conn = WaitingConn { fd: 1, state: http::OPEN, .. };
    let c .= conn;   // a reference, as the loops pass: start_wait keeps the timer in it
    fn early(ev: http::Event, st: bool&, out: http::Reply) {
        if ev.kind == http::REQUEST {
            http::later(out, 60000);
            http::take_input(out);
        } else if ev.kind == http::END {
            http::respond(out, 200, "text/plain", "early");
        }
    }
    input.append("POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 6\r\n\r\nabc");
    let r1, d1, f1 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, early) { false };
    assert(c.x.stream.rearm && !http::start_wait(c, timers) && timers.count == 1);
    input.clear();
    input.append("def");
    let r2, d2, f2 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, early) { false };
    assert(ends_with(out, "early") && c.state == http::OPEN && !c.x.stream.waiting);
    if c.x.stream.rearm { assert(!http::start_wait(c, timers)); }
    print("an early answer: timers armed: ", timers.count);
}

fn main() {
    test_wait_liveness();
    test_upgraded_wait();
    test_upgrade_at_wake();
    test_hold_input();
    test_take_input();
    test_early_answer_frees_timer();
}
