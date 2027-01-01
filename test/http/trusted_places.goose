// Which connection gives way with Config.max_trusted, on serve_epoll, serve's
// ring, and the emulated ring, each with 4 places, 2 of them for marked
// connections:
//
// - A busy one the handler hasn't marked keeps its place for 500 ms, and gives
//   it up after.
// - A marked one loses its mark with its next request's head, even one the
//   loop refuses itself, over HTTP/1.1 and h2, and goes first then, as one that
//   was answered.
// - One answered after the loop last looked for a place goes before an older
//   busy one, and so does one refused before its body came.
// - A client that comes once, behind 100 that say nothing, gets in.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;

let HALF = "GET / HTTP/1.1\r\nHo";

fn handle(ev: http::Event, out: http::Reply) {
    guard ev.kind == http::REQUEST else { return; }
    if ev.req.target == "/known" { http::respond(out, 200, "text/plain", str("marked ", out.trust())); }
    else { http::respond(out, 401, "text/plain", ""); }
}

let EPOLL = 0;
let RING = 1;
let EMULATED = 2;

thread_fn worker(cfg: http::Config, loop_kind: i64) {
    let e = if loop_kind == EPOLL {
        http::serve_epoll(cfg, false) { ev, st, out => handle(ev, out); }
    } else {
        var ring = cfg;
        ring.emulate_ring = loop_kind == EMULATED;
        http::serve(ring, false) { ev, st, out => handle(ev, out); }
    };
    http::exit_on_error(e);
}

fn dial(port: i32, first: const u8[:]) -> http::Socket {
    for i in 500 {
        let s, e = http::connect("127.0.0.1", port, 5000);
        if e.code == 0 {
            if first.len > 0 { assert(http::send_all(s, first, 1000).code == 0); }
            // The loop takes them in this order, at times of their own.
            check::apart(5);
            return s;
        }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
}

// What comes on s until ENOUGH says so, it ends, or ms pass, and whether it
// ended.
fn read<ENOUGH>(s: http::Socket, ms: i64) -> u8[>..], bool {
    var got: u8[>..]  = [];
    var buf: u8[4096] = [0; 4096];
    let by = http::net_clock_ms() + ms;
    while !ENOUGH(got) {
        let left = by - http::net_clock_ms();
        guard left > 0 else { break; }
        let n = http::recv(s, buf, left);
        if n == -http::EAGAIN || n == -http::ETIMEDOUT || n == -http::EINTR { continue; }
        guard n > 0 else { return got, true; }
        got.append(buf[..n]);
    }
    return got, false;
}

// Whether s gives way: one that should has time to.
fn gone(s: http::Socket, should: bool) -> const u8[:] {
    let got, ended = read(s, if should { 5000 } else { 100 }) { false };
    return if ended { "gone" } else { "stays" };
}

fn enter(port: i32) -> http::Socket, u8[>..] {
    let s = dial(port, "GET /known HTTP/1.1\r\nHost: x\r\n\r\n");
    let got, ended = read(s, 10000) { it => find(it, "marked") >= 0 && !ends_with(it, "marked ") };
    let at = find(got, "marked");
    var text: u8[>..] = [];
    text.append(if at < 0 { "nothing" } else { got[at..] });
    return s, text;
}

fn hang_up(all: http::Socket[>..]&) {
    for &s in all { http::hangup(s); }
    all.clear();
    // For the loop to see them close.
    sleep_ms(200);
}

// The :status of stream id's response, or 0.
fn h2_status(got: const u8[:], id: i64) -> i64 {
    var dec = http::hpack_table();
    var at = 0;
    var code = 0;
    loop {
        let f, size, err = http::h2_parse(got[at..], http::H2_MAX_FRAME_SIZE);
        guard size > 0 else { break; }
        at += size;
        guard f.kind == http::H2_HEADERS else { continue; }
        var scratch: u8[>..] = [];
        http::hpack_decode(dec, f.data, scratch) { n, v =>
            if n == ":status" && f.stream == id {
                let k, ok = parse_int(v);
                code = k;
            }
        };
    }
    return code;
}

fn h2_request(out: u8[>..]&, enc: http::HpackTable&, id: i64, path: const u8[:], length: const u8[:]) {
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", "POST");
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", path);
    http::hpack_encode(enc, fb, ":authority", "localhost");
    if length.len > 0 { http::hpack_encode(enc, fb, "content-length", length); }
    http::h2_write_headers(out, id, fb, length.len == 0);
}

thread_fn run(by: i64, port: i32, h2_port: i32) {
    var all: http::Socket[>..] = [];
    let from = http::net_clock_ms();
    for i in 4 { all.push(dial(port, HALF)); }
    let a, said = enter(port);
    check::say(str("  a client while four are busy: ", said, ", after their 500 ms ", http::net_clock_ms() - from >= 500));
    all.push(a);
    hang_up(all);

    var enc = http::hpack_table();
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { .. });
    h2_request(out, enc, 1, "/known", "");
    let known = dial(h2_port, out);
    var got, over = read(known, 5000) { it => find(it, "marked true") >= 0 };
    all.push(known);
    for i in 3 { all.push(dial(port, HALF)); }
    out.clear();
    h2_request(out, enc, 3, "/known", "999999999");
    assert(http::send_all(known, out, 1000).code == 0);
    let more, over2 = read(known, 5000) { it =>
        var both: u8[>..] = [];
        both.append(got);
        both.append(it);
        h2_status(both, 3) > 0
    };
    got.append(more);
    let b, said2 = enter(port);
    check::say(str("  a marked one the loop refused: ", h2_status(got, 1), ", ", h2_status(got, 3), ", ", gone(known, true),
          "; the client in its place: ", said2));
    all.push(b);
    hang_up(all);

    // Refused and shut down, it lingers, as its client doesn't close.
    let known1, said4 = enter(port);
    all.push(known1);
    for i in 3 { all.push(dial(port, HALF)); }
    assert(http::send_all(known1, "POST /known HTTP/1.1\r\nHost: x\r\nContent-Length: 999999999\r\n\r\n", 1000).code == 0);
    let refusal, over3 = read(known1, 5000) { it => find(it, "\r\n\r\n") >= 0 };
    let b1, said5 = enter(port);
    check::say(str("  over HTTP/1.1: ", said4, ", ", refusal[..12], "; the client in its place: ", said5, "; the oldest busy one: ", gone(all[1], false)));
    all.push(b1);
    hang_up(all);

    for i in 3 { all.push(dial(port, HALF)); }
    sleep_ms(700);
    all.push(dial(port, "POST /no HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n"));
    read(all[3], 5000) { it => find(it, "\r\n\r\n") >= 0 };
    all.push(dial(port, HALF));
    check::say(str("  one refused before its body: ", gone(all[3], true), "; the oldest busy one: ", gone(all[0], false)));
    hang_up(all);

    for i in 4 { all.push(dial(port, HALF)); }
    sleep_ms(700);
    all.push(dial(port, HALF));
    let first = gone(all[0], true);
    assert(http::send_all(all[2], "st: x\r\n\r\n", 1000).code == 0);
    read(all[2], 5000) { it => find(it, "\r\n\r\n") >= 0 };
    all.push(dial(port, HALF));
    let answered = gone(all[2], true);
    check::say(str("  of four busy ones, the first: ", first, "; the third, answered since: ", answered, "; the second: ", gone(all[1], false)));
    hang_up(all);

    for i in 100 {
        let s, e = http::connect("127.0.0.1", port, 5000);
        assert(e.code == 0);
        all.push(s);
    }
    let at = http::net_clock_ms();
    let c, said3 = enter(port);
    check::say(str("  one that comes once, behind 100 silent: ", said3, ", in time ", http::net_clock_ms() - at < 3000));
    all.push(c);
    hang_up(all);
    check::said(by);
}

fn main() {
    let port = check::ports(6);
    let kinds = check::loops();
    var ids: i64[>..] = [];
    for kind, i: i32 in kinds {
        var cfg = http::Config { address: "127.0.0.1", port: port + 2 * i, workers: 1, max_conns: 4, max_trusted: 2,
                                 head_first: true, request_ms: 30000, body_ms: 30000, linger_ms: 30000, .. };
        if !check::on_windows() { cfg.listeners.push(http::Listener { port: port + 2 * i + 1, h2c: true }); }
        ids.push(thread_spawn(worker, cfg, kind));
    }
    // Each loop's clients on a thread of their own.
    var names: const u8[:][..3] = [];
    for kind, i: i32 in kinds {
        names.push(["serve_epoll", "serve", "serve, emulated"][kind]);
        ids.push(thread_spawn(run, i as i64, port + 2 * i, if check::on_windows() { port + 2 * i } else { port + 2 * i + 1 }));
    }
    check::print_said(names);
    http::stop();
    for id in ids { thread_wait(id); }
}
