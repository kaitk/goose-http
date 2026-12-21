// Exchanges that wait: a later key's liveness and its timer through later,
// abandon, and answer, a wait that finds no room, an upgraded exchange that
// gets the client's bytes while it waits, and a request's body that a wait
// takes, then holds.
import std;
import http from "../../";
import check from "../";

let GET = "GET /plaintext HTTP/1.1\r\nHost: x\r\n\r\n";

struct WaitingConn { fd: i32, state: u8, tls: i32 = -1, x: http::Exchange<bool> }

// A connection in slot of box, as a loop's accept makes it: each request
// draws the key its exchange waits with.
fn conn(box: http::Box, slot: i64) -> WaitingConn {
    var c = WaitingConn { fd: 1, state: http::OPEN, .. };
    c.x.stream.later = http::address(box, http::later_base(slot));
    return c;
}

// conn, with the key its first request draws, for a test that calls later
// with no request.
fn asked(box: http::Box, slot: i64) -> WaitingConn {
    var c = conn(box, slot);
    c.x.stream.later.key = http::later_draw(slot);
    return c;
}

fn test_wait_liveness(box: http::Box) {
    var c = asked(box, 0);
    var out: u8[>..] = [];
    var keep = true;
    let reply = http::Reply { buf: out, common: check::COMMON, keep_alive: keep, minor: 1, head: false, stream: c.x.stream };
    let to = http::later(reply, 1000);
    assert(http::mail_live(to));
    assert(http::mail_send(to, 0, "now") == http::SENT);
    // The timer is booked at the call; a second later replaces it.
    assert(c.x.stream.waiting && http::armed(http::wait_timers, c.x.stream.timer) && http::wait_timers.count == 1);
    let left = http::wait_timers.cells[c.x.stream.timer.slot].at - http::timer_clock();
    assert(left > 900000 && left <= 1000001);
    http::later(reply, 1000);
    assert(http::wait_timers.count == 1);
    // later at CLOSED finds no room: nothing would end that wait.
    var closed = false;
    http::abandon(c) { ev, st, out =>
        assert(ev.kind == http::CLOSED && !http::mail_live(to));
        // The address a table of exchanges was keyed by at REQUEST.
        let at_closed = out.stream.later;
        assert(at_closed.key == to.key && at_closed.box.slot == to.box.slot && at_closed.box.gen == to.box.gen);
        let again = http::later(out, 1000);
        assert(!out.stream.waiting && again.box.slot < 0 && http::wait_on(out).box.slot < 0);
        closed = true;
    };
    assert(closed && !http::mail_live(to) && http::wait_timers.count == 0 && !http::armed(http::wait_timers, c.x.stream.timer));
    print("later and abandon: the timer is booked at the call, the key goes stale, and later at CLOSED doesn't wait");
    print("  the address at CLOSED is the one later gave");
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
    let rest, done, full = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, ev, answer_now, check::go_on) { false };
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
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, ev, piece_by_piece, check::go_on) { false };
    let pieces = c.x.stream.later;
    assert(c.x.stream.waiting && http::mail_live(pieces));
    let more = http::Event { kind: http::WAKE, req: nothing, data: "more", .. };
    http::answer(c, input, 0, out, check::COMMON, cfg, fresh, false, 0, more, piece_by_piece, check::go_on) { false };
    assert(c.x.stream.waiting && http::mail_live(pieces));
    let last = http::Event { kind: http::WAKE, req: nothing, data: "last", .. };
    http::answer(c, input, 0, out, check::COMMON, cfg, fresh, false, 0, last, piece_by_piece, check::go_on) { false };
    assert(!c.x.stream.waiting && !http::mail_live(pieces) && http::wait_timers.count == 0);
    print("a reply in pieces: live through WAKE, stale once answered");
}

// A waiting exchange holds back the requests pipelined behind it, but an
// upgraded one gets the client's bytes as BODY, and end stops its wait.
fn test_upgraded_wait(box: http::Box) {
    let nothing = http::Request { .. };
    let cfg = http::Config { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let fresh = false;
    var out:   u8[>..] = [];
    var input: u8[>..] = [];

    var held = conn(box, 1);
    input.append(GET);
    input.append(GET);
    fn wait_now(ev: http::Event, st: bool&, out: http::Reply) { http::later(out, 1000); }
    let rest, done, full = http::answer(held, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, wait_now, check::go_on) { false };
    assert(done == 1 && rest == GET.len && held.x.stream.waiting && out.len == 0);
    print("waiting: the pipelined request is held back");

    var c = conn(box, 2);
    input.clear();
    input.append("GET /chat HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: echo\r\n\r\nping");
    fn echo(ev: http::Event, st: bool&, out: http::Reply) {
        if ev.kind == http::REQUEST {
            http::upgrade(out, "echo");
            http::later(out, 1000);
        } else if ev.kind == http::BODY || ev.kind == http::WAKE {
            http::send(out, ev.data);
            if ev.data == "bye" { http::end(out); }
            if ev.kind == http::WAKE { http::later(out, 1000); }
        }
    }
    let r1, d1, f1 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, echo, check::go_on) { false };
    assert(r1 == 0 && d1 == 2 && c.x.stream.waiting && ends_with(out, "\r\n\r\nping"));
    input.clear();
    input.append("pong");
    out.clear();
    let r2, d2, f2 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, echo, check::go_on) { false };
    assert(r2 == 0 && d2 == 1 && c.x.stream.waiting && out == "pong");
    // As the loop does, before WAKE.
    c.x.stream.waiting = false;
    let reply = http::Event { kind: http::WAKE, req: nothing, data: "reply", .. };
    out.clear();
    http::answer(c, input, 0, out, check::COMMON, cfg, fresh, false, 0, reply, echo, check::go_on) { false };
    // Waiting again from WAKE, the client says goodbye: end closes, and stops
    // the wait, its timer and address with it.
    let t = c.x.stream.timer;
    let to = c.x.stream.later;
    assert(c.x.stream.waiting && out == "reply" && c.state == http::OPEN && http::armed(http::wait_timers, t) &&
           http::mail_live(to));
    input.clear();
    input.append("bye");
    out.clear();
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, echo, check::go_on) { false };
    assert(!c.x.stream.waiting && out == "bye" && c.state == http::CLOSING);
    assert(!http::armed(http::wait_timers, t) && !http::mail_live(to));
    print("upgraded: ping, pong, reply, bye");
}

// An exchange that waits, then upgrades at its WAKE, as a proxy does once
// its upstream has answered 101: the bytes held while it waited, and those
// after, come as BODY.
fn test_upgrade_at_wake(box: http::Box) {
    let nothing = http::Request { .. };
    let cfg = http::Config { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let fresh = false;
    var out:   u8[>..] = [];
    var input: u8[>..] = [];
    var c = conn(box, 3);
    input.append("GET /chat HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: echo\r\n\r\nping");
    fn late(ev: http::Event, st: bool&, out: http::Reply) {
        if ev.kind == http::REQUEST { http::later(out, 1000); }
        else if ev.kind == http::WAKE { http::upgrade(out, "echo"); }
        else if ev.kind == http::BODY { http::send(out, ev.data); }
    }
    let r1, d1, f1 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, late, check::go_on) { false };
    assert(r1 == 4 && d1 == 1 && c.x.stream.waiting && out.len == 0);
    // As the loop does: the held bytes at rbuf's front, then WAKE.
    input.clear();
    input.append("ping");
    c.x.stream.waiting = false;
    let wake = http::Event { kind: http::WAKE, req: nothing, data: "101", .. };
    let r2, d2, f2 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, wake, late, check::go_on) { false };
    assert(r2 == 0 && starts_with(out, "HTTP/1.1 101 ") && ends_with(out, "\r\n\r\nping"));
    input.clear();
    input.append("pong");
    out.clear();
    let r3, d3, f3 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, late, check::go_on) { false };
    assert(r3 == 0 && d3 == 1 && out == "pong" && c.state == http::OPEN);
    print("upgraded at WAKE: held ping, then pong, as BODY");
}

// An upgraded exchange whose wait holds its client's bytes (hold_input) gets
// none while it waits, and gets them at the wait's end. The next wait, which
// doesn't ask, takes them, and its timer keeps the time it was given. A later
// while the exchange waits keeps the hold.
fn test_hold_input(box: http::Box) {
    let nothing = http::Request { .. };
    let cfg = http::Config { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let fresh = false;
    var out:   u8[>..] = [];
    var input: u8[>..] = [];
    var c = conn(box, 4);
    input.append("GET /chat HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: echo\r\n\r\n");
    fn relay(ev: http::Event, st: bool&, out: http::Reply) {
        if ev.kind == http::REQUEST { http::upgrade(out, "echo"); }
        else if ev.kind == http::BODY {
            http::send(out, ev.data);
            http::later(out, 250);
            if ev.data == "hold" || ev.data == "twice" || ev.data == "double" { http::hold_input(out); }
            if ev.data == "double" { http::hold_input(out); }
            if ev.data == "twice" { http::later(out, 250); }
        }
    }
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, relay, check::go_on) { false };
    input.clear();
    input.append("hold");
    out.clear();
    let before = http::timer_clock();
    let r1, d1, f1 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, relay, check::go_on) { false };
    let after = http::timer_clock();
    assert(r1 == 0 && d1 == 1 && out == "hold" && c.x.stream.waiting && c.x.stream.wait_ms == -251);
    // The held wait's timer falls due 250 ms on, as an unheld one's would.
    let t = c.x.stream.timer;
    assert(http::armed(http::wait_timers, t));
    let at = http::wait_timers.cells[t.slot].at;
    assert(at >= before + 1 + 250000 && at <= after + 1 + 250000);
    input.clear();
    input.append("more");
    out.clear();
    let r2, d2, f2 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, relay, check::go_on) { false };
    assert(r2 == 4 && d2 == 0 && out.len == 0);
    c.x.stream.waiting = false;
    let tick = http::Event { kind: http::TIMEOUT, req: nothing, .. };
    let r3, d3, f3 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, tick, relay, check::go_on) { false };
    assert(r3 == 0 && d3 == 2 && out == "more" && c.x.stream.waiting && c.x.stream.wait_ms == 250);
    input.clear();
    input.append("free");
    out.clear();
    let r4, d4, f4 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, relay, check::go_on) { false };
    assert(r4 == 0 && d4 == 1 && out == "free");
    print("hold_input: held while waiting, then BODY at the wait's end");
    input.clear();
    input.append("double");
    out.clear();
    let r7, d7, f7 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, relay, check::go_on) { false };
    assert(r7 == 0 && d7 == 1 && out == "double" && c.x.stream.waiting && c.x.stream.wait_ms == -251);
    input.clear();
    input.append("x");
    out.clear();
    let r8, d8, f8 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, relay, check::go_on) { false };
    assert(r8 == 1 && d8 == 0 && out.len == 0);
    c.x.stream.waiting = false;
    let r9, d9, f9 = http::answer(c, input, r8, out, check::COMMON, cfg, fresh, false, 0, tick, relay, check::go_on) { false };
    assert(r9 == 0 && d9 == 2 && out == "x");
    print("  hold_input twice in one call holds");
    input.clear();
    input.append("twice");
    out.clear();
    let r5, d5, f5 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, relay, check::go_on) { false };
    assert(r5 == 0 && d5 == 1 && out == "twice" && c.x.stream.waiting && c.x.stream.wait_ms == -251);
    input.clear();
    input.append("held");
    out.clear();
    let r6, d6, f6 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, relay, check::go_on) { false };
    assert(r6 == 4 && d6 == 0 && out.len == 0 && http::armed(http::wait_timers, c.x.stream.timer));
    http::abandon(c) { ev, st, out => };
    print("  a later asked again keeps the hold");
}

// A wait that takes the request's body (take_input) gets its pieces and END
// while it waits, holds the next request back until its WAKE, and ends when a
// piece is refused.
fn test_take_input(box: http::Box) {
    let nothing = http::Request { .. };
    let cfg = http::Config { max_body: 100, .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let fresh = false;
    var out:   u8[>..] = [];
    var input: u8[>..] = [];
    var log:   u8[>..] = [];
    var c = conn(box, 5);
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
    let r1, d1, f1 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, proxy, check::go_on) { false };
    assert(r1 == 0 && d1 == 2 && c.x.stream.waiting && out.len == 0);
    input.clear();
    input.append("defghij");
    input.append(GET);
    let r2, d2, f2 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, proxy, check::go_on) { false };
    assert(r2 == GET.len && d2 == 2 && c.x.stream.waiting && out.len == 0);
    print("take_input: ", log);
    c.x.stream.waiting = false;
    let wake = http::Event { kind: http::WAKE, req: nothing, .. };
    let r3, d3, f3 = http::answer(c, input, r2, out, check::COMMON, cfg, fresh, false, 0, wake, proxy, check::go_on) { false };
    let first = find(out, "early");
    assert(r3 == 0 && d3 == 2 && first > 0 && first < find(out, "next") && ends_with(out, "next") &&
           c.state == http::OPEN);
    print("  then WAKE answers, and the next request after it");
    // A chunk too long for max_body, refused while the wait takes the body.
    var d = conn(box, 6);
    input.clear();
    input.append("POST /up HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nffff\r\nab");
    out.clear();
    let r4, d4, f4 = http::answer(d, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, proxy, check::go_on) { false };
    assert(d4 == 1 && d.state == http::CLOSING && !d.x.stream.waiting && starts_with(out, "HTTP/1.1 413 "));
    print("  a refused piece ends the wait: 413, closing");
}

// How test_hold_taken_body's handler holds the body at its first piece.
let HOLDS = ["hold", "hold twice", "later, hold", "hold, later", "hold, take", "hold, failed wait_socket"];

// A wait that takes the request's body, then holds it (hold_input) at its
// first piece, gets no more BODY while it waits, nor END, and the request
// pipelined behind it waits too. The next wait that takes the body gets the
// rest in order. The hold stands whether the wait is asked again, before or
// after hold_input, or not, and hold_input twice holds; take_input after it
// in the same call takes the body again, and a wait_socket that fails keeps
// the hold. A piece that ends a Content-Length body is followed by END at
// once, held or not. hold_input on a wait that holds the body already, as a
// fresh one does, leaves it held.
fn test_hold_taken_body(box: http::Box) {
    let nothing = http::Request { .. };
    let cfg = http::Config { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let wake = http::Event { kind: http::WAKE, req: nothing, .. };
    let fresh = false;
    var out:   u8[>..]     = [];
    var input: u8[>..]     = [];
    var log:   u8[>..]     = [];
    var how:   const u8[:] = "";
    var first = true;
    fn proxy(ev: http::Event, st: bool&, out: http::Reply) {
        if ev.kind == http::REQUEST && ev.req.method == "GET" {
            http::respond(out, 200, "text/plain", "next");
        } else if ev.kind == http::REQUEST {
            http::later(out, 1000);
            if how == "later at REQUEST, hold" { http::hold_input(out); } else { http::take_input(out); }
            first = true;
            log.append("R");
        } else if ev.kind == http::BODY {
            format(log, " B:", ev.data);
            guard first else { return; }
            first = false;
            if how == "hold" {
                http::hold_input(out);
            } else if how == "hold twice" {
                http::hold_input(out);
                http::hold_input(out);
            } else if how == "later, hold" {
                http::later(out, 1000);
                http::hold_input(out);
            } else if how == "hold, later" {
                http::hold_input(out);
                http::later(out, 1000);
            } else if how == "hold, take" {
                http::hold_input(out);
                http::take_input(out);
            } else if how == "hold, failed wait_socket" {
                http::hold_input(out);
                assert(http::wait_socket(out, http::Socket { fd: 0 }, http::READABLE, 10).code == http::ENOSYS);
            }
        } else if ev.kind == http::END {
            log.append(if ev.trailers.len > 0 { " E+trailers" } else { " E" });
            http::respond(out, 200, "text/plain", "done");
        } else if ev.kind == http::WAKE {
            log.append(" W");
            http::later(out, 1000);
            http::take_input(out);
        }
    }
    for m in HOLDS {
        how = m;
        log.clear();
        out.clear();
        var c = conn(box, 9);
        input.clear();
        input.append("POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\n\r\nabc");
        let r1, d1, f1 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, proxy, check::go_on) { false };
        assert(r1 == 0 && d1 == 2 && c.x.stream.waiting && out.len == 0);
        input.clear();
        input.append("defghij");
        input.append(GET);
        let r2, d2, f2 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, proxy, check::go_on) { false };
        if c.x.stream.waiting {
            assert(r2 == input.len && d2 == 0 && out.len == 0);
            c.x.stream.waiting = false;
            http::answer(c, input, r2, out, check::COMMON, cfg, fresh, false, 0, wake, proxy, check::go_on) { false };
        }
        assert(find(out, "done") > 0 && ends_with(out, "next") && !c.x.stream.waiting && c.state == http::OPEN);
        print("hold_input at a taken body's BODY, ", m, ": ", log);
        http::abandon(c) { ev, st, out => };
    }
    how = "hold";
    log.clear();
    out.clear();
    var d = conn(box, 9);
    input.clear();
    input.append("POST /up HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n");
    // What the answer leaves of rbuf, the chunk's CRLF, comes before the rest.
    let r0, d0, f0 = http::answer(d, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, proxy, check::go_on) { false };
    input.resize(r0, 0);
    input.append("4\r\ndefg\r\n0\r\nX-T: 1\r\n\r\n");
    let r3, d3, f3 = http::answer(d, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, proxy, check::go_on) { false };
    assert(r3 == input.len && d3 == 0 && out.len == 0 && d.x.stream.waiting);
    d.x.stream.waiting = false;
    http::answer(d, input, r3, out, check::COMMON, cfg, fresh, false, 0, wake, proxy, check::go_on) { false };
    assert(ends_with(out, "done") && !d.x.stream.waiting);
    print("  chunked, its trailers held too: ", log);
    http::abandon(d) { ev, st, out => };
    log.clear();
    out.clear();
    var e = conn(box, 9);
    input.clear();
    input.append("POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\n");
    http::answer(e, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, proxy, check::go_on) { false };
    input.clear();
    input.append("abc");
    http::answer(e, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, proxy, check::go_on) { false };
    assert(ends_with(out, "done") && !e.x.stream.waiting);
    print("  held at the last piece of a Content-Length body: ", log);
    http::abandon(e) { ev, st, out => };
    // A wait that holds the body, as a fresh one does, still holds it after
    // hold_input.
    how = "later at REQUEST, hold";
    log.clear();
    out.clear();
    var f = conn(box, 9);
    input.clear();
    input.append("POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\n\r\nabc");
    let r4, d4, f4 = http::answer(f, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, proxy, check::go_on) { false };
    assert(r4 == 3 && d4 == 1 && out.len == 0 && f.x.stream.waiting && f.x.stream.wait_ms == 1000);
    print("  hold_input on a wait that holds the body already: ", log);
    http::abandon(f) { ev, st, out => };
}

// A body piece answered while the wait takes the body ends the wait, and
// gives its timer back at once: the one place in the table is free for
// another exchange, on a connection that stays open.
fn test_early_answer_frees_timer(box: http::Box) {
    let nothing = http::Request { .. };
    let cfg = http::Config { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let fresh = false;
    var out:   u8[>..] = [];
    var input: u8[>..] = [];
    http::timer_reset(http::wait_timers, 1);
    var c = conn(box, 7);
    fn early(ev: http::Event, st: bool&, out: http::Reply) {
        if ev.kind == http::REQUEST {
            http::later(out, 60000);
            http::take_input(out);
        } else if ev.kind == http::END {
            http::respond(out, 200, "text/plain", "early");
        }
    }
    input.append("POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: 6\r\n\r\nabc");
    let r1, d1, f1 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, early, check::go_on) { false };
    assert(c.x.stream.waiting && http::wait_timers.count == 1);
    input.clear();
    input.append("def");
    let r2, d2, f2 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, early, check::go_on) { false };
    assert(ends_with(out, "early") && c.state == http::OPEN && !c.x.stream.waiting);
    print("an early answer: timers armed: ", http::wait_timers.count);
}

// With no room for its timer, later doesn't wait and says so at once: the
// address it returns takes no message. A handler that answers nothing then
// gets 500, and an open response whose MORE waits again without room closes
// after that one MORE, rather than be called again and again.
fn test_no_room(box: http::Box) {
    let nothing = http::Request { .. };
    let cfg = http::Config { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let fresh = false;
    var out:   u8[>..] = [];
    var input: u8[>..] = [];
    var calls = 0;
    http::timer_reset(http::wait_timers, 0);
    var c = conn(box, 8);
    fn ignores(ev: http::Event, st: bool&, out: http::Reply) {
        calls++;
        if ev.kind == http::REQUEST && ev.req.target == "/open" { http::begin(out, 200, -1); }
        let to = http::later(out, 1000);
        assert(!out.stream.waiting && to.box.slot < 0 && !http::mail_live(to) && http::wait_on(out).box.slot < 0);
    }
    input.append(GET);
    let r1, d1, f1 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, ignores, check::go_on) { false };
    assert(d1 == 1 && calls == 1 && starts_with(out, "HTTP/1.1 500 ") && c.state == http::CLOSING);
    print("no room: later doesn't wait, and a handler that answers nothing gets 500");
    var d = conn(box, 9);
    input.clear();
    input.append("GET /open HTTP/1.1\r\nHost: x\r\n\r\n");
    out.clear();
    calls = 0;
    let r2, d2, f2 = http::answer(d, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, ignores, check::go_on) { false };
    assert(d2 == 2 && calls == 2 && starts_with(out, "HTTP/1.1 200 ") && d.state == http::CLOSING);
    print("  an open response that waits again at MORE without room closes after one MORE");
}

// later at DONE, the access log's call, finds no room: its stream is a copy
// that nothing waits on.
fn test_later_at_done(box: http::Box) {
    let nothing = http::Request { .. };
    let cfg = http::Config { log: true, .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let fresh = false;
    var out:   u8[>..] = [];
    var input: u8[>..] = [];
    var done = 0;
    var c = conn(box, 1);
    fn logs(ev: http::Event, st: bool&, out: http::Reply) {
        if ev.kind == http::DONE {
            done++;
            let to = out.stream.later;
            http::later(out, 1000);
            assert(!out.stream.waiting && out.stream.later.key == to.key && out.stream.later.box.slot == to.box.slot);
            assert(to.key == c.x.stream.later.key && to.box.slot == c.x.stream.later.box.slot);
        } else {
            http::respond(out, 200, "text/plain", "ok");
        }
    }
    input.append(GET);
    let r, d, f = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, logs, check::go_on) { false };
    assert(done == 1 && http::wait_timers.count == 0 && !http::mail_live(c.x.stream.later));
    print("later at DONE doesn't wait, and books no timer");
}

// wait_on keeps the limit the wait was booked with, to the microsecond,
// through any number of wakes; it finds no room for an exchange that hasn't
// waited.
fn test_wait_on(box: http::Box) {
    let nothing = http::Request { .. };
    let cfg = http::Config { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let woken = http::Event { kind: http::WAKE, req: nothing, .. };
    let fresh = false;
    var out:   u8[>..] = [];
    var input: u8[>..] = [];
    var c = conn(box, 2);
    var at = 0;
    var kept = 0;
    fn waits(ev: http::Event, st: bool&, out: http::Reply) {
        if ev.kind == http::REQUEST {
            assert(http::wait_on(out).box.slot < 0 && !out.stream.waiting);
            http::later(out, 100);
            at = http::wait_timers.cells[out.stream.timer.slot].at;
        } else {
            let to = http::wait_on(out);
            if out.stream.waiting && to.key == out.stream.later.key && http::wait_timers.cells[out.stream.timer.slot].at == at { kept++; }
        }
    }
    input.append(GET);
    let r, d, f = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, waits, check::go_on) { false };
    for i in 1000 {
        // As the loop's delivered does.
        c.x.stream.waiting = false;
        http::answer(c, input, 0, out, check::COMMON, cfg, fresh, false, 0, woken, waits, check::go_on) { false };
    }
    assert(c.x.stream.waiting && http::wait_timers.count == 1);
    print("wait_on: 1000 wakes kept the limit ", kept, " times");
    http::abandon(c) { ev, st, out => };
    // Mail the loop takes after the limit, before its TIMEOUT: wait_on finds
    // no room, and the handler answers.
    var d = asked(box, 4);
    var keep = true;
    let reply = http::Reply { buf: out, common: check::COMMON, keep_alive: keep, minor: 1, head: false, stream: d.x.stream };
    http::later(reply, 0);
    sleep_ms(2);
    d.x.stream.waiting = false;
    assert(http::armed(http::wait_timers, d.x.stream.timer));
    let late = http::wait_on(reply);
    assert(late.box.slot < 0 && !d.x.stream.waiting);
    print("wait_on after the limit, before its TIMEOUT: no room");
    http::abandon(d) { ev, st, out => };
    // At BODY, an upgraded exchange still waits on its overdue timer: wait_on
    // there ends the wait rather than leave it looking as if it went on.
    var u = conn(box, 5);
    var at_body = true;
    fn upgraded(ev: http::Event, st: bool&, out: http::Reply) {
        if ev.kind == http::REQUEST {
            http::upgrade(out, "echo");
            http::later(out, 0);
        } else if ev.kind == http::BODY {
            assert(out.stream.waiting);
            let to = http::wait_on(out);
            at_body = out.stream.waiting || to.box.slot >= 0;
        }
    }
    input.clear();
    input.append("GET /chat HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: echo\r\n\r\n");
    http::answer(u, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, upgraded, check::go_on) { false };
    sleep_ms(2);
    input.clear();
    input.append("ping");
    http::answer(u, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, upgraded, check::go_on) { false };
    assert(!at_body && !u.x.stream.waiting);
    print("wait_on at BODY after the limit: the exchange no longer waits");
    http::abandon(u) { ev, st, out => };
}

// A wait_socket that fails leaves the wait it would have joined as it was:
// here, with no loop to watch the socket, ENOSYS.
fn test_wait_socket_fails(box: http::Box) {
    var c = asked(box, 3);
    var out: u8[>..] = [];
    var keep = true;
    let reply = http::Reply { buf: out, common: check::COMMON, keep_alive: keep, minor: 1, head: false, stream: c.x.stream };
    let to = http::later_reply(reply, 5000);
    let t = c.x.stream.timer;
    let at = http::wait_timers.cells[t.slot].at;
    let e = http::wait_socket(reply, http::Socket { fd: 0 }, http::READABLE, 10);
    assert(e.code == http::ENOSYS);
    let s = c.x.stream;
    assert(s.waiting && http::armed(http::wait_timers, s.timer) && http::wait_timers.cells[s.timer.slot].at == at);
    assert(http::mail_live(to) && http::wait_timers.count == 1);
    print("a wait_socket that fails leaves the wait, its limit, and its reply's address as they were");
    http::abandon(c) { ev, st, out => };
    // The exchange's first wait: it doesn't wait, and its address takes no
    // mail.
    var d = asked(box, 3);
    let first = http::Reply { buf: out, common: check::COMMON, keep_alive: keep, minor: 1, head: false, stream: d.x.stream };
    assert(http::wait_socket(first, http::Socket { fd: 0 }, http::READABLE, 10).code == http::ENOSYS);
    assert(!d.x.stream.waiting && http::wait_timers.count == 0);
    print("  and a first one, an address that takes no mail: ", !d.x.stream.live && !http::mail_live(d.x.stream.later));
    http::abandon(d) { ev, st, out => };
}

// A wait that has ended keeps no handle to its timer: once the timer's cell
// comes round to the same generation as another exchange's, wait_on finds
// no room, and later leaves the other's timer booked.
fn test_ended_timer(box: http::Box) {
    var a = asked(box, 6);
    var b = asked(box, 7);
    var out: u8[>..] = [];
    var keep = true;
    let ra = http::Reply { buf: out, common: check::COMMON, keep_alive: keep, minor: 1, head: false, stream: a.x.stream };
    let rb = http::Reply { buf: out, common: check::COMMON, keep_alive: keep, minor: 1, head: false, stream: b.x.stream };
    http::later(ra, 1000);
    let t = a.x.stream.timer;
    // As the loop does at WAKE, and then after a handler that answered.
    a.x.stream.waiting = false;
    http::retire(a.x.stream);
    // 2^32 - 1 reuses on, b's wait books the same cell at the same generation.
    http::wait_timers.cells[t.slot].gen = t.gen;
    http::later(rb, 1000);
    assert(b.x.stream.timer.slot == t.slot && b.x.stream.timer.gen == t.gen);
    let on = http::wait_on(ra);
    print("a wait that ended: wait_on ", if on.box.slot < 0 && !a.x.stream.waiting { "finds no room" } else { "waits" });
    http::later(ra, 1000);
    print("  later leaves another's timer booked: ", http::armed(http::wait_timers, b.x.stream.timer));
    http::abandon(a) { ev, st, out => };
    http::abandon(b) { ev, st, out => };
}

// closed_reply, for a framework's own CLOSED or DONE call: later and wait_on
// there find no room, and its writes, its keep_alive, and its stream leave the
// exchange's as they were.
fn test_closed_reply(box: http::Box) {
    var c = asked(box, 8);
    var out: u8[>..] = [];
    var keep = true;
    let reply = http::Reply { buf: out, common: check::COMMON, keep_alive: keep, minor: 1, head: false, stream: c.x.stream };
    http::later(reply, 1000);
    let t = c.x.stream.timer;
    var sink: u8[>..] = [];
    var keep_closed = false;
    var st = http::Stream { .. };
    let closed = http::closed_reply(reply, sink, keep_closed, st);
    let to = http::later(closed, 1000);
    assert(!closed.stream.waiting && to.box.slot < 0 && closed.stream.later.key == c.x.stream.later.key);
    assert(http::wait_on(closed).box.slot < 0 && http::later(closed, 1000).box.slot < 0 && !closed.stream.waiting);
    assert(c.x.stream.live && http::mail_live(c.x.stream.later) && http::armed(http::wait_timers, t));
    http::respond(closed, 200, "text/plain", "nowhere");
    closed.keep_alive = false;
    assert(out.len == 0 && sink.len > 0 && keep && c.x.stream.waiting && c.x.stream.timer.slot == t.slot &&
           c.x.stream.timer.gen == t.gen && http::wait_timers.count == 1);
    print("closed_reply: later finds no room, and the exchange's reply stays as it was");
    http::abandon(c) { ev, st, out => };
}

fn main() {
    let box, err = http::mail_open(2, 8, 0, 2 * 10, http::KEY_SHIFT);
    assert(err.code == 0);
    http::timer_reset(http::wait_timers, 8);
    test_wait_liveness(box);
    test_upgraded_wait(box);
    test_upgrade_at_wake(box);
    test_hold_input(box);
    test_take_input(box);
    test_hold_taken_body(box);
    test_early_answer_frees_timer(box);
    test_no_room(box);
    http::timer_reset(http::wait_timers, 8);
    test_later_at_done(box);
    test_wait_on(box);
    test_wait_socket_fails(box);
    test_ended_timer(box);
    test_closed_reply(box);
    http::mail_close(box);
}
