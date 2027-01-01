// A stream window gone negative after a SETTINGS reduction is legal (RFC 9113
// §6.9.2), and an empty final DATA with END_STREAM may still be sent (§6.9.1):
// the response ends exactly once, on a zero-length DATA that debits no credit,
// and the process survives. Before data_frames clamped its length, that empty
// final sliced with a negative n and aborted every worker. Also covered: the
// 1-byte final request DATA variant (the crash is in the response-end path, so
// it reaches the same empty response end), a non-empty final response held
// until WINDOW_UPDATE credit comes and then completed exactly once, trailers
// carrying END_STREAM with no preceding empty DATA, and the window-0 and
// positive-window controls. Every scenario runs on a fresh connection, over
// each loop: on Windows over IOCP alone.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;

struct St { kind: i64 = 0 }

// The streaming shape the audit's PoC used: the response opens at REQUEST and
// ends at END. /deferred sends a last piece at END, /trailers ends with
// trailer fields. A whole request gets no END event, so it ends at REQUEST.
fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST {
        st.kind = if ev.req.target == "/deferred" { 1 } else if ev.req.target == "/trailers" { 2 } else { 0 };
        out.begin(200, -1);
        out.send("x");
        if ev.whole {
            if st.kind == 2 { out.end("x-t: 1\r\n"); } else { out.end(); }
        }
    } else if ev.kind == http::END {
        if st.kind == 1 { out.send("yz"); }
        if st.kind == 2 { out.end("x-t: 1\r\n"); } else { out.end(); }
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

// Reads stream 1's frames until a recv times out, with a short grace once its
// END_STREAM came so a duplicate end would show. Appends to status and body,
// and returns how the stream ended ("data:<len>", "headers", "rst", or ""),
// how many END_STREAMs were seen, and how many bare empty DATA frames (no
// END_STREAM) came — which the trailers scenario must show as none.
fn read1(s: http::Socket, ms: i64, status: u8[>..]&, body: u8[>..]&) -> u8[>..], i64, i64 {
    var got: u8[>..]   = [];
    var buf: u8[16384] = [0; 16384];
    var dec = http::hpack_table();
    var at = 0;
    var wait = ms;
    var end: u8[>..] = [];
    var ends = 0;
    var bare = 0;
    loop {
        let n = http::recv(s, buf, wait);
        guard n > 0 else { break; }
        got.append(buf[..n]);
        loop {
            let f, size, err = http::h2_parse(got[at..], http::H2_MAX_FRAME_SIZE);
            guard size > 0 else { break; }
            at += size;
            guard f.stream == 1 else { continue; }
            if f.kind == http::H2_HEADERS {
                var scratch: u8[>..] = [];
                http::hpack_decode(dec, f.data, scratch) { name, v => if name == ":status" { status.append(v); } };
                if f.flags & http::H2_END_STREAM != 0 { end.append("headers"); ends += 1; }
            } else if f.kind == http::H2_DATA {
                body.append(f.data);
                if f.data.len == 0 && f.flags & http::H2_END_STREAM == 0 { bare += 1; }
                if f.flags & http::H2_END_STREAM != 0 {
                    var e: u8[>..] = [];
                    format(e, "data:", f.data.len);
                    end.append(e);
                    ends += 1;
                }
            } else if f.kind == http::H2_RST_STREAM {
                end.append("rst");
            }
        }
        if ends > 0 { wait = 200; }
    }
    return end, ends, bare;
}

// One scenario on a fresh connection: POST path with an 8,193-byte body (past
// the 8,192 gather bound, so the handler is called at REQUEST), the peer's
// initial window 1, then set to final_win before the final DATA of final_len
// bytes with END_STREAM. With update, a WINDOW_UPDATE of 5 on stream 1 follows
// the first read. Returns what stream 1's response looked like in each phase.
fn scenario(port: i32, path: const u8[:], final_win: i64, final_len: i64, update: bool) -> u8[>..] {
    var s = dial(port);
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { initial_window_size: 1 });
    var enc = http::hpack_table();
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", "POST");
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", path);
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, 1, fb, false);
    var big: u8[>..] = [];
    for i in 8193 { big.push(0x41); }
    http::h2_write_data(out, 1, big, false);
    http::h2_write_settings(out, http::H2Settings { initial_window_size: final_win });
    var fin: u8[>..] = [];
    for i in final_len { fin.push(0x41); }
    http::h2_write_data(out, 1, fin, true);
    assert(http::send_all(s, out, 2000).code == 0);
    var status: u8[>..] = [];
    var body:   u8[>..] = [];
    let end1, ends1, bare1 = read1(s, 400, status, body);
    var r: u8[>..] = [];
    format(r, status, " body=", body, " end=", if end1.len > 0 { end1 } else { "none" }, " ends=", ends1, " bare=", bare1);
    if update {
        var wu: u8[>..] = [];
        http::h2_write_window_update(wu, 1, 5);
        assert(http::send_all(s, wu, 2000).code == 0);
        let end2, ends2, bare2 = read1(s, 2000, status, body);
        var r2: u8[>..] = [];
        format(r2, " then body=", body, " end=", if end2.len > 0 { end2 } else { "none" }, " ends=", ends1 + ends2, " bare=", bare1 + bare2);
        r.append(r2);
    }
    http::hangup(s);
    return r;
}

// A plain whole GET on a fresh connection: the process still serves after the
// attack scenarios.
fn health(port: i32) -> u8[>..] {
    var s = dial(port);
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { .. });
    var enc = http::hpack_table();
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", "GET");
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", "/health");
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, 1, fb, true);
    assert(http::send_all(s, out, 2000).code == 0);
    var status: u8[>..] = [];
    var body:   u8[>..] = [];
    let end, ends, bare = read1(s, 2000, status, body);
    http::hangup(s);
    var r: u8[>..] = [];
    format(r, status, " body=", body, " end=", if end.len > 0 { end } else { "none" }, " ends=", ends, " bare=", bare);
    return r;
}

fn check_all(port: i32) {
    check::say(str("  negative window, empty final request DATA: ", scenario(port, "/abort", 0, 0, false)));
    check::say(str("  negative window, 1-byte final request DATA: ", scenario(port, "/abort", 0, 1, false)));
    check::say(str("  still serving after the attacks: ", health(port)));
    check::say(str("  window held at 0 (control): ", scenario(port, "/abort", 1, 0, false)));
    check::say(str("  window positive (control): ", scenario(port, "/abort", 2, 0, false)));
    check::say(str("  non-empty final response, credit later: ", scenario(port, "/deferred", 0, 0, true)));
    check::say(str("  trailers at a negative window: ", scenario(port, "/trailers", 0, 0, false)));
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
