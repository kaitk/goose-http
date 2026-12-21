// drop_input on HTTP/1.1, through answer as the loops drive it: what comes of
// the body after the drop is thrown away and counted, unparsed, with no BODY
// or END and no 413 or 400; MORE comes as DISCARDED lets output go on, with
// no input; DISCARDED learns when max_drain is used up; a dropped exchange's
// wait holds nothing back and gets no MORE; one that answers nothing gets
// 500; and the connection closes after the response.
import std;
import http from "../../";
import check from "../";

struct Conn { fd: i32, state: u8, tls: i32 = -1, x: http::Exchange<i64> }

// The events the handler got, a letter each.
var trace: u8[>..] = [];
// What the handler does at REQUEST, the BODY it drops at in AT_BODY, and
// the calls its response lasts.
var mode: u8 = 0;
var drop_at = 1;
var pieces = 0;
// What DISCARDED answers, the used it was last given, and its calls.
var room = true;
var used = false;
var asked = 0;

let BEGIN:   u8 = 0; // drop and begin, and a piece at each MORE
let WAIT:    u8 = 1; // drop and wait; WAKE begins
let NOTHING: u8 = 2; // drop and answer nothing
let ENDS:    u8 = 3; // drop and answer whole
let AT_BODY: u8 = 4; // drop at BODY drop_at, and begin there

fn discarded(u: bool) -> bool {
    used = u;
    asked++;
    return room;
}

fn letter(kind: u8) -> u8 {
    return if kind == http::REQUEST { 'R' } else if kind == http::BODY { 'B' } else if kind == http::END { 'E' }
           else if kind == http::MORE { 'M' } else if kind == http::WAKE { 'W' } else if kind == http::TIMEOUT { 'T' }
           else if kind == http::DONE { 'D' } else if kind == http::CLOSED { 'C' } else { '?' };
}

fn handle(ev: http::Event, st: i64&, out: http::Reply) {
    trace.push(letter(ev.kind));
    if ev.kind == http::REQUEST {
        st = 0;
        if mode == AT_BODY { return; }
        http::drop_input(out);
        if mode == BEGIN { http::begin(out, 200, -1); }
        else if mode == WAIT { http::later(out, 1000); }
        else if mode == ENDS { http::respond(out, 200, "text/plain", "early"); }
    } else if ev.kind == http::BODY {
        st++;
        if st == drop_at {
            http::drop_input(out);
            http::begin(out, 200, -1);
        }
    } else if ev.kind == http::MORE || ev.kind == http::WAKE {
        if ev.kind == http::WAKE { http::begin(out, 200, -1); }
        pieces--;
        if pieces <= 0 { http::end(out); } else { http::send(out, "piece"); }
    }
}

fn conn(box: http::Box) -> Conn {
    var c = Conn { fd: 1, state: http::OPEN, .. };
    c.x.stream.later = http::address(box, http::later_base(0));
    return c;
}

fn bytes(n: i64) -> u8[>..] {
    var b: u8[>..] = [];
    b.resize(n, 'u');
    return b;
}

fn post(length: i64, extra: const u8[:] = "") -> u8[>..] {
    return str("POST /up HTTP/1.1\r\nHost: x\r\n", extra, "Content-Length: ", length, "\r\n\r\n");
}

fn reset(m: u8, n: i64) {
    trace.clear();
    mode = m;
    pieces = n;
    room = true;
    used = false;
    asked = 0;
}

fn has(out: const u8[:], text: const u8[:]) -> bool { find(out, text) >= 0 }

fn main() {
    let box, err = http::mail_open(2, 8, 0, 2 * 10, http::KEY_SHIFT);
    assert(err.code == 0);
    http::timer_reset(http::wait_timers, 8);
    let nothing = http::Request { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let fresh: i64 = 0;
    var cfg = http::Config { max_drain: 5000, .. };
    var out:   u8[>..] = [];
    var input: u8[>..] = [];

    // Dropped and begun at REQUEST: the body in the read buffer is counted,
    // and MORE goes on to the end with no more input.
    reset(BEGIN, 3);
    var c = conn(box);
    input = post(100000);
    input.append(bytes(1000));
    let r1, d1, f1 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
    assert(r1 == 0 && trace == "RMMM" && c.x.taken == 1000 && !used && c.state == http::CLOSING);
    assert(has(out, "Connection: close\r\n") && has(out, "piece") && out.len >= 5 && out[out.len - 5..] == "0\r\n\r\n");
    print("at REQUEST: ", trace, ", ", c.x.taken, " bytes thrown away, then the connection closes");

    // While DISCARDED holds output back, input is thrown away with no call.
    reset(BEGIN, 3);
    room = false;
    c = conn(box);
    out.clear();
    input = post(100000);
    input.append(bytes(1000));
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
    input = bytes(6000);
    let r2, d2, f2 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
    assert(r2 == 0 && d2 == 0 && trace == "R" && c.x.taken == 7000 && used && c.state == http::OPEN);
    room = true;
    let r3, d3, f3 = http::answer(c, input, 0, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
    assert(d3 == 3 && trace == "RMMM" && c.state == http::CLOSING);
    print("output held back: input thrown away with no call, max_drain used up; then MORE with no input");

    // A wait after the drop takes the input and holds nothing; no MORE
    // until its WAKE, which begins the response.
    reset(WAIT, 3);
    c = conn(box);
    out.clear();
    input = post(100000);
    input.append(bytes(1000));
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
    assert(trace == "R" && c.x.stream.waiting && out.len == 0 && c.x.taken == 1000);
    input = bytes(2000);
    let r4, d4, f4 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
    assert(r4 == 0 && d4 == 0 && c.x.taken == 3000 && out.len == 0 && c.x.stream.waiting);
    c.x.stream.waiting = false;
    let wake = http::Event { kind: http::WAKE, req: nothing, .. };
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, wake, handle, discarded) { false };
    assert(trace == "RWMM" && c.x.taken == 5000 && used && c.state == http::CLOSING && http::wait_timers.count == 0);
    print("a wait: ", trace, ", the input thrown away meanwhile, nothing held");

    // A drop with no answer gets 500, and its DONE comes once: no CLOSED
    // after it.
    reset(NOTHING, 0);
    cfg.log = true;
    c = conn(box);
    out.clear();
    input = post(100000);
    input.append(bytes(10));
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
    http::abandon(c, handle);
    assert(trace == "RD" && has(out, " 500 ") && c.state == http::CLOSING);
    cfg.log = false;
    print("no answer: 500, then ", trace);

    // A drop that answers whole with the read buffer past max_drain: counted
    // before the close.
    reset(ENDS, 0);
    cfg.max_drain = 500;
    c = conn(box);
    out.clear();
    input = post(100000);
    input.append(bytes(1000));
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
    assert(trace == "R" && c.x.taken == 1000 && c.state == http::CLOSING && has(out, "Connection: close\r\n"));
    print("answered whole: ", c.x.taken, " bytes counted, then the close");

    // max_drain: used up on reaching it, and 0 uses it at once.
    for k in 4 {
        reset(BEGIN, 2);
        room = false;
        cfg.max_drain = if k == 3 { 0 } else { 1000 };
        c = conn(box);
        out.clear();
        input = post(100000);
        input.append(bytes(if k == 0 { 999 } else if k == 1 { 1000 } else if k == 2 { 1001 } else { 0 }));
        http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
        print("max_drain ", cfg.max_drain, ", ", c.x.taken, " bytes: ", if used { "used up" } else { "not yet" });
        http::abandon(c, handle);
        assert(trace == "RC");
    }
    print("  an open response abandoned: CLOSED once");
    cfg.max_drain = 5000;

    // Dropped at a chunked BODY: the rest goes unparsed, a partial size line
    // and bytes that aren't chunks included, past max_body.
    reset(AT_BODY, 100);
    drop_at = 2;
    room = false;
    c = conn(box);
    out.clear();
    input.clear();
    input.append("POST /up HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n8000\r\n");
    input.append(bytes(1000));
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
    input = bytes(0x8000 - 1000);
    input.append("\r\n5");
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
    assert(trace == "RBB" && c.x.taken == 3);
    cfg.max_body = 100;
    input = bytes(300);
    input[0] = 'z';
    let r5, d5, f5 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
    assert(trace == "RBB" && r5 == 0 && d5 == 0 && !has(out, " 400 ") && !has(out, " 413 ") && c.state == http::OPEN);
    print("chunked, dropped at BODY: ", trace, ", ", c.x.taken, " bytes thrown away unparsed, past max_body");
    http::abandon(c, handle);
    cfg.max_body = http::MAX_BODY;

    // Dropped at the final Content-Length BODY: no END, and the request
    // pipelined after it isn't answered.
    reset(AT_BODY, 2);
    drop_at = 2;
    c = conn(box);
    out.clear();
    input = post(30000);
    input.append(bytes(10000));
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
    input = bytes(20000);
    input.append("GET /next HTTP/1.1\r\nHost: x\r\n\r\n");
    let r6, d6, f6 = http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
    assert(trace == "RBBMM" && r6 == 0 && c.state == http::CLOSING && has(out, "Connection: close\r\n"));
    print("dropped at the last BODY: ", trace, ", the pipelined request unanswered");

    // Expect: 100-continue isn't answered for a dropped body.
    reset(WAIT, 1);
    c = conn(box);
    out.clear();
    input = post(100000, "Expect: 100-continue\r\n");
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
    assert(out.len == 0 && c.x.stream.waiting);
    http::abandon(c, handle);
    print("Expect: no 100 Continue for a dropped body");

    // A whole request that drops closes after its response.
    reset(ENDS, 0);
    c = conn(box);
    out.clear();
    input = post(5);
    input.append("hello");
    input.append("GET /next HTTP/1.1\r\nHost: x\r\n\r\n");
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle, discarded) { false };
    assert(trace == "R" && c.state == http::CLOSING && has(out, "Connection: close\r\n") && c.x.body == http::BodyReader.None);
    print("a whole request: answered, then the close");
    http::mail_close(box);
}
