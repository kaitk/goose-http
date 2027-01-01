// A header block may take at most H2_CONTINUATION_CAP (64) CONTINUATION
// frames past its HEADERS; the 65th ends the connection with ENHANCE_YOUR_CALM.
// Frame count is the CPU amplifier the gathered-block byte cap does not bound
// (task 094.03): before the cap, a flood of tiny fragments ran unbounded.
// Covers the boundary both ways (63 and 64 accepted, 65 refused, also when
// the 65th is final), two capped blocks in a row on one connection, fragmented
// trailers at and past the cap, a single-frame HEADERS after a fragmented
// block, the empty-fragment control budget still tripping across blocks, and
// a large-fragment control. Every scenario runs on a fresh connection, over
// each loop: on Windows over IOCP alone.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;

struct St { kind: i64 = 0 }

// Every scenario's request is whole by the time its block completes, so the
// handler answers at REQUEST.
fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST && ev.whole {
        http::respond(out, 200, "text/plain", "ok");
    }
}

thread_fn worker(cfg: http::Config, epoll: bool) {
    let e = if epoll { http::serve_epoll(cfg, St { .. }) { ev, st, out => handle(ev, st, out); } }
            else { http::serve(cfg, St { .. }) { ev, st, out => handle(ev, st, out); } };
    if e.code != 0 { http::report(e); }
}

fn dial(port: i32) -> http::Socket {
    for i in 500 {
        let s, e = http::connect("127.0.0.1", port, 1000);
        if e.code == 0 { return s; }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
}

// One frame, written raw so the fragment count is exact.
fn frame(out: u8[>..]&, kind: u8, flags: u8, stream: i64, payload: const u8[:]) {
    out.push((payload.len >> 16) as! u8);
    out.push((payload.len >> 8) as! u8);
    out.push(payload.len as! u8);
    out.push(kind);
    out.push(flags);
    out.push((stream >> 24) as! u8);
    out.push((stream >> 16) as! u8);
    out.push((stream >> 8) as! u8);
    out.push(stream as! u8);
    out.append(payload);
}

// A valid GET field block, padded with ordinary headers past 80 bytes so it
// can be split into 65 one-byte fragments.
fn get_block() -> u8[>..] {
    var enc = http::hpack_table();
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", "GET");
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", "/");
    http::hpack_encode(enc, fb, ":authority", "localhost");
    for i in 12 {
        var name: u8[>..] = [];
        format(name, "x-pad-", i);
        http::hpack_encode(enc, fb, name, "aaaaaaaaaaaaaaaa");
        if fb.len >= 80 { break; }
    }
    return fb;
}

// Appends a request whose field block fb goes as one HEADERS frame (with
// END_STREAM when end_stream) and exactly n CONTINUATION frames, the last
// with END_HEADERS. The HEADERS frame takes fb[..max(fb.len - n, 0)]; the
// CONTINUATIONs take one byte each while bytes remain, empty past that.
fn fragmented(out: u8[>..]&, fb: const u8[:], n: i64, stream: i64, end_stream: bool) {
    let head = max(fb.len - n, 0);
    var flags: u8 = if end_stream { http::H2_END_STREAM } else { 0 };
    if n == 0 { flags |= http::H2_END_HEADERS; }
    frame(out, http::H2_HEADERS, flags, stream, fb[..head]);
    var at = head;
    for i in n {
        let take = min(fb.len - at, 1);
        var fl: u8 = 0;
        if i == n - 1 { fl = http::H2_END_HEADERS; }
        frame(out, http::H2_CONTINUATION, fl, stream, fb[at..at + take]);
        at += take;
    }
}

// Appends a request whose whole field block fb rides in the HEADERS frame
// (END_STREAM), followed by n empty CONTINUATION frames, the last with
// END_HEADERS. The empty non-final ones spend the control budget.
fn fragmented_empty(out: u8[>..]&, fb: const u8[:], n: i64, stream: i64) {
    frame(out, http::H2_HEADERS, http::H2_END_STREAM, stream, fb);
    for i in n {
        var fl: u8 = 0;
        if i == n - 1 { fl = http::H2_END_HEADERS; }
        frame(out, http::H2_CONTINUATION, fl, stream, "");
    }
}

// Reads until a recv times out, collecting each stream's :status, which
// streams ended, and any GOAWAY's error code (-1 for none).
fn read(s: http::Socket) -> u8[>..] {
    var got: u8[>..]   = [];
    var buf: u8[16384] = [0; 16384];
    var dec = http::hpack_table();
    var at = 0;
    var r:    u8[>..] = [];
    var ends: u8[>..] = [];
    var goaway = -1;
    loop {
        let n = http::recv(s, buf, 400);
        guard n > 0 else { break; }
        got.append(buf[..n]);
        loop {
            let f, size, err = http::h2_parse(got[at..], http::H2_MAX_FRAME_SIZE);
            guard size > 0 else { break; }
            at += size;
            if f.kind == http::H2_GOAWAY { goaway = f.error as i64; }
            guard f.stream != 0 else { continue; }
            if f.kind == http::H2_HEADERS {
                var scratch: u8[>..] = [];
                http::hpack_decode(dec, f.data, scratch) { name, v =>
                    if name == ":status" { format(r, "s", f.stream, "=", v, " "); }
                };
            }
            if f.flags & http::H2_END_STREAM != 0 { format(ends, "s", f.stream, " "); }
        }
    }
    var out: u8[>..] = [];
    format(out, r, "ended:", ends, " ");
    if goaway < 0 { out.append("goaway=none"); } else { format(out, "goaway=", goaway); }
    return out;
}

fn run(port: i32, bytes: const u8[:]) -> u8[>..] {
    var s = dial(port);
    assert(http::send_all(s, bytes, 2000).code == 0);
    let r = read(s);
    http::hangup(s);
    return r;
}

// The connection preface and an empty SETTINGS.
fn open(out: u8[>..]&) {
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { .. });
}

fn check_all(port: i32) {
    let fb = get_block();
    var b: u8[>..] = [];
    open(b);
    fragmented(b, fb, 63, 1, true);
    check::say(str("  63 CONTINUATIONs: ", run(port, b)));
    b.clear();
    open(b);
    fragmented(b, fb, 64, 1, true);
    check::say(str("  64 CONTINUATIONs (the cap): ", run(port, b)));
    b.clear();
    open(b);
    fragmented(b, fb, 65, 1, true);
    check::say(str("  65 CONTINUATIONs, the last final: ", run(port, b)));
    b.clear();
    open(b);
    fragmented(b, fb, 64, 1, true);
    fragmented(b, fb, 64, 3, true);
    check::say(str("  two capped blocks on one connection: ", run(port, b)));
    // Fragmented trailers: a request HEADERS and a DATA, then the trailing
    // block split across HEADERS and CONTINUATIONs, END_STREAM on the HEADERS.
    var tfb: u8[>..] = [];
    var tenc = http::hpack_table();
    http::hpack_encode(tenc, tfb, "x-t", "1");
    b.clear();
    open(b);
    var enc = http::hpack_table();
    var rb: u8[>..] = [];
    http::hpack_encode(enc, rb, ":method", "GET");
    http::hpack_encode(enc, rb, ":scheme", "http");
    http::hpack_encode(enc, rb, ":path", "/");
    http::hpack_encode(enc, rb, ":authority", "localhost");
    frame(b, http::H2_HEADERS, http::H2_END_HEADERS, 1, rb);
    frame(b, http::H2_DATA, 0, 1, "x");
    fragmented(b, tfb, 64, 1, true);
    check::say(str("  fragmented trailers at the cap: ", run(port, b)));
    b.clear();
    open(b);
    frame(b, http::H2_HEADERS, http::H2_END_HEADERS, 1, rb);
    frame(b, http::H2_DATA, 0, 1, "x");
    fragmented(b, tfb, 65, 1, true);
    check::say(str("  fragmented trailers past the cap: ", run(port, b)));
    b.clear();
    open(b);
    fragmented(b, fb, 64, 1, true);
    var enc2 = http::hpack_table();
    var sb: u8[>..] = [];
    http::hpack_encode(enc2, sb, ":method", "GET");
    http::hpack_encode(enc2, sb, ":scheme", "http");
    http::hpack_encode(enc2, sb, ":path", "/");
    http::hpack_encode(enc2, sb, ":authority", "localhost");
    http::h2_write_headers(b, 3, sb, true);
    check::say(str("  single-frame HEADERS after a fragmented block: ", run(port, b)));
    // The empty-fragment control budget, across two blocks: 63 empty
    // non-final CONTINUATIONs each spend control, so the second block trips
    // the connection-wide budget (burst 100) partway through.
    b.clear();
    open(b);
    fragmented_empty(b, fb, 64, 1);
    fragmented_empty(b, fb, 64, 3);
    check::say(str("  empty-fragment control across two blocks: ", run(port, b)));
    b.clear();
    open(b);
    let half = fb.len / 2;
    frame(b, http::H2_HEADERS, http::H2_END_STREAM, 1, fb[..half]);
    frame(b, http::H2_CONTINUATION, http::H2_END_HEADERS, 1, fb[half..]);
    check::say(str("  one large CONTINUATION (control): ", run(port, b)));
}

thread_fn run(by: i64, port: i32) {
    check_all(port);
    check::said(by);
}

fn main() {
    // Every loop at once.
    let names: const u8[:][..2] = if check::on_windows() { ["serve"] } else { ["serve_epoll", "serve"] };
    let port = check::ports(names.len as i32);
    var ids: i64[>..] = [];
    for name, i in names {
        let cfg = http::Config { address: "127.0.0.1", port: port + i as i32, workers: 1, h2c: true, .. };
        ids.push(thread_spawn(worker, cfg, name == "serve_epoll"));
        ids.push(thread_spawn(run, i, port + i as i32));
    }
    check::print_said(names);
    http::stop();
    for id in ids { thread_wait(id); }
}
