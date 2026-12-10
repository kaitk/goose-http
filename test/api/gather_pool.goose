// The worker's gather pool and its budget: a promise made at admission and
// refused there, runs that grow only within their promise, and gather's
// promise of a body's bytes as they arrive, with 503 where the budget can't
// hold them.
import std;
import http from "../../";
import check from "../";

// The parts: what a budget of 100 bytes promises, and what a run takes.
fn test_parts() {
    http::gather_budget(100);
    var a = http::Gather { .. };
    var b = http::Gather { .. };
    assert(http::gather_promise(a, 60));
    assert(!http::gather_promise(b, 50) && b.most == 0 && http::gather_promised == 60);
    // A run never passes its promise, so the budget is never passed.
    assert(http::gather_piece(a, "0123456789"));
    assert(a.cap == 60 && a.len == 10);
    var fifty: u8[>..] = [];
    for i in 50 { fifty.push('x'); }
    assert(http::gather_piece(a, fifty) && a.len == 60);
    assert(!http::gather_piece(a, "y") && a.len == 60);
    check::same(http::gathered[a.at..a.at + 10], "0123456789");
    // gather_clear frees the run and keeps the promise; release_gather gives
    // both back.
    http::gather_clear(a);
    assert(a.cap == 0 && a.len == 0 && a.most == 60 && http::gather_promised == 60);
    assert(!http::gather_promise(b, 50));
    http::release_gather(a);
    assert(a.most == 0 && http::gather_promised == 0);
    assert(http::gather_promise(b, 50));
    http::release_gather(b);
    http::release_gather(b);
    assert(http::gather_promised == 0);
    // A run that starts at 16 KB, doubling, stops at its promise.
    http::gather_budget(http::GATHER_BUDGET);
    assert(http::gather_promise(a, 20000));
    assert(http::gather_piece(a, "z") && a.cap == 16384);
    var more: u8[>..] = [];
    for i in 16384 { more.push('m'); }
    assert(http::gather_piece(a, more) && a.cap == 20000);
    http::release_gather(a);
    print("parts: promised at admission, refused there, runs within their promise");
}

// gather_head's runs: a Content-Length body's, of the head and the body's
// exact size, placed at the head, and a chunked body's, promised limit
// bytes and grown within them.
fn test_heads() {
    var buf: u8[>..] = [];
    let req = check::request("POST", "Content-Length: 10\r\n", buf);
    var g = http::Gather { .. };
    assert(http::gather_head(g, req, 100));
    assert(g.most == g.head + 10 && g.cap == g.most && http::gather_promised == g.most);
    let at = g.at;
    assert(http::gather_piece(g, "abcdefghij") && g.at == at && g.cap == g.most);
    http::release_gather(g);
    let chunked = check::request("POST", "Transfer-Encoding: chunked\r\n", buf);
    assert(http::gather_head(g, chunked, 100));
    assert(g.most == g.head + 100 && g.cap == g.most);
    http::release_gather(g);
    assert(http::gather_head(g, chunked, 1 << 20));
    assert(g.most == g.head + (1 << 20) && g.cap == 16384);
    http::release_gather(g);
    assert(http::gather_promised == 0);
    print("gather_head: an exact run for a Content-Length, a promise of the limit for chunked");
}

// A request gathered into St.body, under the worker's budget, one event at
// a time: what the handler got, the response, and whether it closes.
struct St { body: http::Gather = http::Gather { .. }, peak: i64 = 0, keep: bool = true, log: u8[..64] = [],
            out: u8[>..] = [] }

let LIMIT = 1 << 20;

// What gather_head promises a body of length bytes, its head included.
fn promise_of(length: i64) -> i64 {
    var buf: u8[>..] = [];
    var g = http::Gather { .. };
    let req = check::request("POST", str("Content-Length: ", length, "\r\n"), buf);
    assert(http::gather_head(g, req, LIMIT));
    let most = g.most;
    http::release_gather(g);
    return most;
}

// REQUEST for a body of length bytes, which come later.
fn open(st: St&, length: i64) {
    var buf: u8[>..] = [];
    let req = check::request("POST", str("Content-Length: ", length, "\r\n"), buf);
    step(st, http::REQUEST, req, "");
}

// Hands gather one event, and checks what its run is promised: no more than
// twice the most it has held, and no less than its run.
fn step(st: St&, kind: u8, req: const http::Request&, data: const u8[:]) {
    var stream = http::Stream { .. };
    let reply = http::Reply { buf: st.out, common: "", keep_alive: st.keep, minor: 1, head: false, stream: stream };
    st.peak = max(st.peak, st.body.len + data.len);
    let none = http::Request { .. };
    http::gather(http::Event { kind: kind, req: if kind == http::REQUEST { req } else { none }, data: data,
                               whole: false, trailers: "" }, st.body, reply, LIMIT) { q, body, o =>
        format(st.log, "[", body.len, " bytes]");
        http::respond(o, 200, "text/plain", "");
    };
    st.peak = max(st.peak, st.body.len);
    assert(st.body.most <= 2 * st.peak && st.body.cap <= st.body.most);
}

// Sends n bytes of body in pieces of size bytes: whether the request was
// still gathering after them.
fn trickle(st: St&, n: i64, size: i64) -> bool {
    var piece: u8[>..] = [];
    piece.resize(size, 'b');
    let none = http::Request { .. };
    var sent = 0;
    while sent < n && st.out.len == 0 {
        let k = min(size, n - sent);
        step(st, http::BODY, none, piece[..k]);
        sent += k;
    }
    return st.out.len == 0;
}

fn test_gather() {
    let none = http::Request { .. };

    // A 1 MiB body, trickled a byte at a time, holds only the bytes it has
    // sent, so a budget too small for it and another body admits both.
    http::gather_budget(promise_of(LIMIT) + promise_of(10) / 2);
    var a = St { .. };
    open(a, LIMIT);
    assert(trickle(a, 3000, 1));
    print("a 1 MiB body, 3000 bytes in: ", a.body.most - a.body.head, " bytes promised past its head");
    var b = St { .. };
    open(b, 10);
    step(b, http::BODY, none, "abcdefghij");
    step(b, http::END, none, "");
    print("a 10-byte body beside it: ", b.log, if b.keep { "" } else { " close" });
    assert(b.body.most == 0);
    // The rest of the 1 MiB comes, and END gives back its promise.
    assert(trickle(a, LIMIT - 3000, 4096));
    step(a, http::END, none, "");
    print("the rest of the 1 MiB: ", a.log, if a.keep { "" } else { " close" });
    assert(a.body.most == 0 && http::gather_promised == 0);

    // Where the budget can't hold a body's next piece even exactly, it gets
    // 503 and the connection closes; its promise goes back.
    http::gather_budget(2000);
    var c = St { .. };
    open(c, LIMIT);
    assert(trickle(c, 1000, 7));
    var d = St { .. };
    open(d, LIMIT);
    // d's promise doubles until the budget has room only for what it holds.
    var exact = false;
    var sent = 0;
    while d.out.len == 0 {
        step(d, http::BODY, none, "0123456");
        if d.out.len == 0 {
            sent += 7;
            if d.body.most == d.body.len && d.body.len > 2 * d.body.head { exact = true; }
        }
    }
    print("a body past the budget: refused after ", sent, " bytes, ",
          if exact { "promised exactly what it held first" } else { "never exactly" }, if d.keep { "" } else { ", close" });
    check::same(d.out,
                "HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\nRetry-After: 1\r\nContent-Length: 0\r\n\r\n");
    assert(d.body.most == 0 && d.body.cap == 0);
    // Later events, and the connection's close, change nothing.
    step(d, http::BODY, none, "0123456");
    step(d, http::CLOSED, none, "");
    assert(d.body.most == 0);
    step(c, http::CLOSED, none, "");
    assert(c.body.most == 0 && http::gather_promised == 0);
    print("its promise and the other's, given back at 503 and CLOSED: ", http::gather_promised, " promised");

    // A body that comes promptly gathers whole, and END or CLOSED gives back
    // its promise.
    http::gather_budget(http::GATHER_BUDGET);
    var e = St { .. };
    open(e, 100000);
    assert(trickle(e, 100000, 16384));
    step(e, http::END, none, "");
    assert(http::gather_promised == 0);
    var f = St { .. };
    open(f, 100000);
    assert(trickle(f, 50000, 16384));
    step(f, http::CLOSED, none, "");
    print("a prompt body: ", e.log, "; after its END and another's CLOSED partway, ", http::gather_promised,
          " promised");
}

fn main() {
    test_parts();
    test_heads();
    test_gather();
}
