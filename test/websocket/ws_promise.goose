// What a WebSocket promises of the worker's gather budget while it holds
// bytes (websocket.goose, ws_hold): no more than twice what it holds, so many
// idle connections each holding a frame head's first bytes leave the budget
// to the rest, and a message that grows past the budget closes with 1013.
import std;
import http from "../../";
import hash from "github.com/kaitk/goose-hash@v0.0.10";
import http.websocket;

// A client's masked frame: fin, opcode, and payload.
fn frame(out: u8[>..]&, fin: bool, op: u8, payload: const u8[:]) {
    out.push((if fin { 0x80 } else { 0 }) | op);
    let n = payload.len;
    if n < 126 {
        out.push(0x80 | n as! u8);
    } else {
        out.push(0x80 | 126);
        out.push((n >> 8) as! u8);
        out.push(n as! u8);
    }
    let key: u8[4] = [0x12, 0x34, 0x56, 0x78];
    out.append(key);
    for b, i in payload { out.push(b ^ key[i & 3]); }
}

// Hands data to ws, step bytes at a time, echoing each message, and returns
// what it sent back. With bounded, checks after each call that ws's run is
// promised no more than twice the most it can have held, and is no larger:
// within a call it may hold what it held before and all the call's bytes,
// and give some back before the call returns.
fn feed(ws: http::WebSocket&, data: const u8[:], step: i64 = 1 << 30, bounded: bool = false) -> u8[>..] {
    var keep = true;
    var stream = http::Stream { .. };
    var out: u8[>..] = [];
    let reply = http::Reply { buf: out, common: "", keep_alive: keep, minor: 1, head: false, stream: stream };
    http::switched(reply);
    var at = 0;
    var peak = 0;
    while at < data.len {
        let to = min(at + step, data.len);
        peak = max(peak, ws.held.len + to - at);
        http::ws_take(data[at..to], ws, reply) { op, msg, o => http::ws_send(o, op, msg); };
        if bounded { assert(ws.held.most <= 2 * peak && ws.held.cap <= ws.held.most); }
        at = to;
    }
    return out;
}

fn main() {
    // 2,000 idle connections at the default limit, each holding the first two
    // bytes of a frame head, under the default budget.
    var head: u8[>..] = [];
    frame(head, true, http::WS_TEXT, "hello");
    var socks: http::WebSocket[>..] = [];
    for i in 2000 { socks.push(http::WebSocket { .. }); }
    var closed = 0;
    for i in socks.len {
        feed(socks[i], head[..2]);
        if socks[i].done { closed += 1; }
    }
    print("2000 idle, 2 bytes each: ", closed, " closed, ", http::gather_promised, " bytes promised");

    // Their frames complete, and each echoes and gives its promise back.
    var echoed = 0;
    for i in socks.len {
        if feed(socks[i], head[2..]).len > 0 { echoed += 1; }
        http::ws_release(socks[i]);
    }
    print("completed: ", echoed, " echoed, ", http::gather_promised, " bytes promised");

    // A message in fragments under a budget far below the limit, held as it
    // comes, a byte per call.
    http::gather_budget(1000);
    var part: u8[>..] = [];
    for i in 100 { part.push('a'); }
    var msg: u8[>..] = [];
    frame(msg, false, http::WS_TEXT, part);
    frame(msg, true, 0, part);
    var a = http::WebSocket { .. };
    let back = feed(a, msg, 1, true);
    print("200 bytes in fragments, budget 1000: ", back.len, " bytes back, ",
          if a.done { "closed" } else { "open" });
    assert(a.held.most == 0 && http::gather_promised == 0);

    // One that grows past the budget closes with 1013 then.
    var big: u8[>..] = [];
    for i in 400 { big.push('a'); }
    msg.clear();
    for i in 3 { frame(msg, false, if i == 0 { http::WS_TEXT } else { 0 }, big); }
    frame(msg, true, 0, big);
    var b = http::WebSocket { .. };
    let refused = feed(b, msg, 7, true);
    print("1600 bytes in fragments, budget 1000: ", refused.len, " bytes back, ",
          if b.done { "closed" } else { "open" }, ", code ", (refused[2] as i32) << 8 | refused[3]);
    http::ws_release(b);
    assert(http::gather_promised == 0);

    // Where the budget has room for what's held but not for twice the
    // promise, the promise grows to what's held: here 65 bytes held of a
    // promise of 64, under a budget of 100, which can't promise 128.
    http::gather_budget(100);
    part.clear();
    for i in 30 { part.push('a'); }
    var fifty: u8[>..] = [];
    for i in 50 { fifty.push('a'); }
    msg.clear();
    frame(msg, false, http::WS_TEXT, fifty);
    frame(msg, true, 0, part);
    var c = http::WebSocket { .. };
    let fitted = feed(c, msg, 1, true);
    print("80 bytes in fragments, budget 100: ", fitted.len, " bytes back, ",
          if c.done { "closed" } else { "open" });
    assert(http::gather_promised == 0);
    http::gather_budget(http::GATHER_BUDGET);

    // With a limit of 100, a message at the limit and a ping split across
    // reads after it hold limit and WS_SLACK bytes, which the promise grows
    // to and stops at; the message echoes after the pong.
    var hundred: u8[>..] = [];
    for i in 100 { hundred.push('a'); }
    var ping: u8[>..] = [];
    for i in 125 { ping.push('p'); }
    msg.clear();
    frame(msg, false, http::WS_TEXT, hundred);
    frame(msg, true, http::WS_PING, ping);
    var d = http::WebSocket { limit: 100, .. };
    var sent = feed(d, msg, 1, true);
    print("limit 100, a ping split after 100 bytes: promised ", d.held.most, " of ",
          d.limit + http::WS_SLACK, ", ", sent.len, " bytes back");
    assert(d.held.most == d.limit + http::WS_SLACK && d.held.len == 100);
    msg.clear();
    frame(msg, true, 0, "");
    sent = feed(d, msg, 1);
    print("and its last fragment: ", sent.len, " bytes back, promised ", d.held.most);

    // A fragment a byte past the limit closes with 1009 at its head, the
    // promise still at most the bound.
    msg.clear();
    frame(msg, false, http::WS_TEXT, hundred);
    frame(msg, true, 0, "a");
    var e = http::WebSocket { limit: 100, .. };
    let over = feed(e, msg, 1, true);
    assert(e.held.most <= e.limit + http::WS_SLACK);
    print("limit 100, 101 bytes in fragments: ", if e.done { "closed" } else { "open" },
          ", code ", (over[2] as i32) << 8 | over[3]);
    http::ws_release(e);
    assert(http::gather_promised == 0);
}
