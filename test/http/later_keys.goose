// Later keys (later_base): an HTTP/1.1 exchange's key counts the requests
// on its connection, so an address held while 2^20 more requests go by on
// it, where the key's 20-bit number of the request repeated, stays STALE,
// and the exchange that waits then gets the reply. Its close moves the
// worker's counter past its keys, so the slot's next connection starts past
// them, unless they were drawn before the counter's own wrap, which stays at
// or above SOCKET_KEYS. A connection's keys stay below REPLY_BIT.
import std;
import http from "../../";
import check from "../";

struct WaitingConn { fd: i32, state: u8, tls: i32 = -1, x: http::Exchange<bool> }

fn sent(r: i32) -> const u8[:] { if r == http::SENT { "SENT" } else if r == http::STALE { "STALE" } else { "other" } }

fn handle(ev: http::Event, st: bool&, out: http::Reply) {
    if ev.kind == http::REQUEST && ev.req.target == "/wait" { http::later(out, 1000); }
    else { http::respond(out, 200, "text/plain", "ok"); }
}

fn main() {
    let box, err = http::mail_open(2, 8, 0, 2, http::KEY_SHIFT);
    assert(err.code == 0);
    // The loop's timer table, which later books its wait in.
    http::timer_reset(http::wait_timers, 1);
    let nothing = http::Request { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let woken = http::Event { kind: http::WAKE, req: nothing, .. };
    let cfg = http::Config { write_buffer: 1 << 30, .. };
    let fresh = false;
    var out:   u8[>..] = [];
    var input: u8[>..] = [];
    var c = WaitingConn { fd: 1, state: http::OPEN, .. };
    c.x.stream.later = http::address(box, http::later_base(0) | http::later_draw());

    input.append("GET /wait HTTP/1.1\r\nHost: x\r\n\r\n");
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle) { false };
    let held = c.x.stream.later;
    assert(c.x.stream.waiting && http::mail_live(held));
    // As the loop's delivered does.
    c.x.stream.waiting = false;
    http::answer(c, input, 0, out, check::COMMON, cfg, fresh, false, 0, woken, handle) { false };
    assert(!http::mail_live(held));

    // The request 2^20 after the held one waits, last in the last batch.
    let batch = 4096;
    input.clear();
    for i in batch { input.append("GET / HTTP/1.1\r\nHost: x\r\n\r\n"); }
    var last: u8[>..] = [];
    last.append(input[..input.len - 27]);
    last.append("GET /wait HTTP/1.1\r\nHost: x\r\n\r\n");
    for i in (1 << 20) / batch {
        out.clear();
        let final = i == (1 << 20) / batch - 1;
        let rest, done, full = http::answer(c, if final { last } else { input }, if final { last.len } else { input.len },
                                            out, check::COMMON, cfg, fresh, false, 0, none, handle) { false };
        assert(rest == 0 && done == batch);
    }
    let next = c.x.stream.later;
    assert(c.x.stream.waiting);
    print("2^20 requests on: the held address ", sent(http::mail_send(held, 0, "old")),
          ", the waiting one's ", sent(http::mail_send(next, 0, "new")));

    http::abandon(c) { ev, st, out => };
    let after = http::later_base(0) | http::later_draw();
    print("the slot's next connection starts past it: ", after > next.key);

    http::later_n = http::LATER_LAST - 1;
    let last = http::later_draw();
    let first = http::later_draw();
    print("past the last number: ", if last == http::LATER_LAST && first == http::SOCKET_KEYS { "SOCKET_KEYS again" } else { "wrong" });

    // A connection drawn before the wrap closes after it: the counter doesn't
    // go back up to its keys, which would wrap again and draw first again.
    var old = WaitingConn { fd: 1, state: http::OPEN, .. };
    old.x.stream.later = http::address(box, http::later_base(1) | (http::LATER_LAST + 5));
    http::abandon(old) { ev, st, out => };
    // Two in a row, the first far behind the last number: neither moves it.
    var mid = WaitingConn { fd: 1, state: http::OPEN, .. };
    mid.x.stream.later = http::address(box, http::later_base(1) | (1 << 42));
    http::abandon(mid) { ev, st, out => };
    var top = WaitingConn { fd: 1, state: http::OPEN, .. };
    top.x.stream.later = http::address(box, http::later_base(1) | http::LATER_LAST);
    http::abandon(top) { ev, st, out => };
    let then = http::later_draw();
    print("closes from before the wrap: next draw ", if then == first + 1 { "goes on" } else { "repeats" });

    // A connection drawn at the last number, at its last request: its key
    // stays below REPLY_BIT, and the response closes it.
    var long = WaitingConn { fd: 1, state: http::OPEN, .. };
    long.x.stream.later = http::address(box, http::later_base(1) | (http::LATER_LAST + (http::MAX_REQUESTS - 1) as u64));
    long.x.served = http::MAX_REQUESTS - 1;
    input.clear();
    input.append("GET / HTTP/1.1\r\nHost: x\r\n\r\n");
    out.clear();
    http::answer(long, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle) { false };
    print("the last request a connection makes: closes ", long.state == http::CLOSING,
          ", its key below REPLY_BIT ", (long.x.stream.later.key & http::REPLY_BIT) == 0);
    http::mail_close(box);
}
