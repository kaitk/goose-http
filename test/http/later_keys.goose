// Later keys (later_draw): each slot numbers its own exchanges. An HTTP/1.1
// request draws its slot's next number, so an address held while 2^20 more
// requests go by on the connection, where a 20-bit number would repeat,
// stays STALE, and the exchange that waits then gets the reply. A close
// leaves every slot's number as it was, in either order. A slot's numbers
// run to REPLY_BIT - 1 and start again at SOCKET_KEYS, so an address held
// through a whole lap of its slot reaches the exchange that then waits.
import std;
import http from "../../";
import check from "../";

struct WaitingConn { fd: i32, state: u8, tls: i32 = -1, x: http::Exchange<bool> }

fn sent(r: i32) -> const u8[:] { if r == http::SENT { "SENT" } else if r == http::STALE { "STALE" } else { "other" } }

fn handle(ev: http::Event, st: bool&, out: http::Reply) {
    if ev.kind == http::REQUEST && ev.req.target == "/wait" { http::later(out, 1000); }
    else { http::respond(out, 200, "text/plain", "ok"); }
}

// A connection in slot of box, as a loop's accept makes it.
fn conn(box: http::Box, slot: i64) -> WaitingConn {
    var c = WaitingConn { fd: 1, state: http::OPEN, .. };
    c.x.stream.later = http::address(box, http::later_base(slot));
    return c;
}

// Answers one request for target on c, with cfg.
fn ask(c: WaitingConn&, target: const u8[:], cfg: const http::Config&) {
    let nothing = http::Request { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    var input: u8[>..] = [];
    input.append("GET ");
    input.append(target);
    input.append(" HTTP/1.1\r\nHost: x\r\n\r\n");
    var out: u8[>..] = [];
    let fresh = false;
    http::answer(c, input, input.len, out, check::COMMON, cfg, fresh, false, 0, none, handle) { false };
}

// The number of key, below its slot.
fn number(key: u64) -> u64 { key & ~http::SLOT_BITS }

fn main() {
    let box, err = http::mail_open(2, 8, 0, 2 * 3, http::KEY_SHIFT);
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
    var c = conn(box, 0);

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

    // Two slots, seeded far apart, each with a connection that made a
    // request: closing them, in either order, moves neither slot's number.
    // The draw reaches slot 2, and so slot 1, first.
    http::later_draw(2);
    http::h1_numbers[1] = 1 << 42;
    http::h1_numbers[2] = http::REPLY_BIT - 100;
    var a = conn(box, 1);
    var b = conn(box, 2);
    ask(a, "/", cfg);
    ask(b, "/", cfg);
    http::abandon(a) { ev, st, out => };
    http::abandon(b) { ev, st, out => };
    let a1 = http::h1_numbers[1];
    let b1 = http::h1_numbers[2];
    a = conn(box, 1);
    b = conn(box, 2);
    ask(a, "/", cfg);
    ask(b, "/", cfg);
    http::abandon(b) { ev, st, out => };
    http::abandon(a) { ev, st, out => };
    print("closes in either order: slot 1 ", a1 == (1 << 42) + 1 && http::h1_numbers[1] == a1 + 1,
          ", slot 2 ", b1 == http::REPLY_BIT - 99 && http::h1_numbers[2] == b1 + 1);

    // A max_requests of 0 sets no limit, past 2^32 requests too.
    a = conn(box, 1);
    a.x.served = 1 << 32;
    ask(a, "/", cfg);
    print("max_requests 0, past 2^32 requests: stays open ", a.state == http::OPEN && a.x.keep_alive);
    http::abandon(a) { ev, st, out => };

    // The last two numbers, and then SOCKET_KEYS again.
    http::h1_numbers[1] = http::REPLY_BIT - 3;
    let n1 = number(http::later_draw(1));
    let n2 = number(http::later_draw(1));
    let n3 = number(http::later_draw(1));
    print("the last numbers: ", n1 == http::REPLY_BIT - 2 && n2 == http::REPLY_BIT - 1,
          ", then SOCKET_KEYS ", n3 == http::SOCKET_KEYS);

    // An address held through a whole lap of slot 1's numbers: the exchange
    // that waits with the same number then gets its message.
    http::h1_numbers[1] = http::REPLY_BIT - 1;
    a = conn(box, 1);
    ask(a, "/wait", cfg);
    let lapped = a.x.stream.later;
    a.x.stream.waiting = false;
    http::retire(a.x.stream);
    assert(!http::mail_live(lapped));
    http::abandon(a) { ev, st, out => };
    http::h1_numbers[1] = http::REPLY_BIT - 1;
    b = conn(box, 1);
    ask(b, "/wait", cfg);
    print("held a whole lap: ", sent(http::mail_send(lapped, 0, "old")),
          ", the same key ", b.x.stream.later.key == lapped.key);
    http::abandon(b) { ev, st, out => };
    http::mail_close(box);
}
