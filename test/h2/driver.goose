// The h2c driver, h2_answer, fed a client's bytes without a socket: the
// preface and settings, a stream's runs freed once when it closes in its
// handler's call, requests whole and with bodies, a response sent in
// pieces, one cut short, a response's fields translated, flow control at a small window, a
// stream that waits while another is answered, one that finds no room to
// wait, streams that wait at once, upgrade answering 501, malformed
// requests, a content-length and a Host as HTTP/1.1 takes them, and an http
// request's authority in :authority, Host, or neither, CONNECT, HEADERS
// that depend on themselves, a body without a content-length gathered, a gathered body refused partway by the
// worker's budget, bodies short of their content-length, Expect, a handler that ends
// keep-alive, the flood guards, a request repeated, which frames move a
// stream, and so the connection's deadline, responses with trailers, a
// request's trailers that come after the server reset its stream, bodies
// dropped (drop_input), a taken body held again (hold_input), and frames in
// flight for a stream the server reset, however many it reset since.
// Each frame the server writes is printed, its Date left out.
import std;
import http from "../../";
import http.hpack;
import http.h2frame;
import check from "../";

struct St { n: i64 = 0, open: bool = false, gathering: bool = false, trailing: bool = false, stalled: bool = false,
            cutting: bool = false, replying: bool = false, dropped: bool = false, holding: bool = false,
            closing: bool = false,
            body: http::Gather = http::Gather { .. } }

// The address of the last /spill-reply's reply wait.
var reply_to = http::MailAddress { .. };

// The grpc-status the next /trailers response ends with, so that each one's
// trailers change the server's HPACK table.
var status_count = 0;

let GATHER_LIMIT = 65536;
struct Conn { fd: i32 = -1, state: u8 = 0, x: http::Exchange<St> }

reusable[] var spill: u8[>..] = [];
reusable var conns: http::H2Conn[>..] = [];
reusable var streams: http::H2Stream<St>[>..] = [];
let fresh = St { .. };
let blank = http::h2_blank(fresh);
var conn = Conn { x: http::Exchange<St> { state: St { .. }, .. }, .. };
var h = 0;
var rbuf: u8[>..] = [];
var rlen = 0;
var cenc = http::hpack_table();
// How request writes :path.
var path_how = http::HPACK_INDEX;
var cdec = http::hpack_table();
var cfg = http::Config { .. };
// What the client hasn't parsed yet of the server's output, and PINGs it
// hasn't printed yet, which come in runs.
var pending: u8[>..] = [];
var pings = 0;
// Whether a stream moved in feed's last call (h2_answer).
var moved = false;
// While quiet, RST_STREAMs, those with NO_ERROR, and CLOSED calls are
// counted, and of the frames only GOAWAY is printed.
var quiet = false;
var rsts = 0;
var calm_rsts = 0;
var closes = 0;
// The loop's clock, in milliseconds, which feed passes as now.
var clock = 0;

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if st.gathering || ev.kind == http::REQUEST && ev.req.target == "/gather" {
        st.gathering = true;
        http::gather(ev, st.body, out, GATHER_LIMIT) { req, body, o =>
            var same = true;
            for i in body.len { if body[i] != ('a' + i % 26) as u8 { same = false; } }
            http::respond(o, 200, "text/plain", str("gathered ", body.len, ", ", if same { "same" } else { "differs" }));
        };
        return;
    }
    if ev.kind == http::CLOSED && st.replying {
        http::later(out, 1000);
        print("  (handler: CLOSED, and a later there waits: ", out.stream.waiting, ")");
        return;
    }
    if ev.kind == http::CLOSED {
        if quiet { closes++; } else { print("  (handler: CLOSED)"); }
        return;
    }
    // /wait-hold takes its body until its first piece, then holds it until
    // its WAKE, which takes it again.
    if st.holding && (ev.kind == http::BODY || ev.kind == http::WAKE) {
        if ev.kind == http::WAKE {
            print("  (handler: WAKE, takes the body again)");
            http::later(out, 60000);
            http::take_input(out);
            return;
        }
        print("  (handler: BODY ", ev.data.len, if st.n == 0 { ", holds" } else { "" }, ")");
        if st.n == 0 { http::hold_input(out); }
        st.n += ev.data.len;
        return;
    }
    if ev.kind == http::WAKE || ev.kind == http::TIMEOUT {
        print("  (handler: ", if ev.kind == http::WAKE { "WAKE" } else { "TIMEOUT" }, ")");
        if st.closing { out.keep_alive = false; }
        if st.open {
            http::send(out, "waited");
            http::end(out);
        } else {
            http::respond(out, 200, "text/plain", "waited");
        }
        return;
    }
    if st.dropped && (ev.kind == http::BODY || ev.kind == http::END) {
        print("  (handler: ", if ev.kind == http::BODY { "BODY" } else { "END" }, " after drop_input)");
        return;
    }
    if ev.kind == http::BODY {
        st.n += ev.data.len;
        return;
    }
    if ev.kind == http::END {
        http::respond(out, 200, "text/plain", str("pieces ", st.n));
        return;
    }
    if ev.kind == http::MORE {
        mores++;
        guard !st.stalled else { return; }
        if st.cutting {
            http::cut(out);
            return;
        }
        st.n++;
        if st.n < 3 { http::send(out, "more ") } else { http::end(out, if st.trailing { "Grpc-Status: 0\r\n" } else { "" }); }
        return;
    }
    guard ev.kind == http::REQUEST else { return; }
    let path = ev.req.target;
    let host, has = http::field_of(ev.req, "host");
    if path == "/" {
        http::respond(out, 200, "text/plain", str("hello ", host));
    } else if path == "/big" {
        var body: u8[>..] = [];
        for i in 100 { body.push(('a' + i % 26) as u8); }
        http::respond(out, 200, "text/plain", body);
    } else if path == "/echo" {
        if ev.whole { http::respond(out, 200, "text/plain", str("whole ", ev.data.len)); }
    } else if path == "/stream" {
        http::begin(out, 200, -1);
        http::send(out, "first ");
    } else if path == "/cut" {
        st.cutting = true;
        http::begin(out, 200, -1);
        http::send(out, "first ");
    } else if path == "/wait" || path == "/wait-close" {
        // /wait-close ends keep-alive at its WAKE.
        st.closing = path == "/wait-close";
        http::later(out, 1000);
    } else if path == "/wait-upload" {
        http::later(out, 60000);
        http::take_input(out);
    } else if path == "/wait-hold" {
        st.holding = true;
        http::later(out, 60000);
        http::take_input(out);
    } else if path == "/wait-open" {
        st.open = true;
        http::begin(out, 200, -1);
        http::later(out, 1000);
    } else if path == "/spill-wait" || path == "/spill-reply" {
        // Its DATA waits for a window while it waits.
        st.open = true;
        http::begin(out, 200, -1);
        http::send(out, "first ");
        if path == "/spill-wait" { http::later(out, 60000); }
        else {
            st.replying = true;
            reply_to = http::later_reply(out, 60000);
        }
    } else if path == "/huge" {
        var body: u8[>..] = [];
        body.resize(70000, 'h');
        http::respond(out, 200, "text/plain", body);
    } else if path == "/close" {
        out.keep_alive = false;
        http::respond(out, 200, "text/plain", "bye");
    } else if path == "/upgrade" {
        http::upgrade(out, "websocket");
    } else if path == "/cookie" {
        let c, ok = http::field_of(ev.req, "cookie");
        http::respond(out, 200, "text/plain", c);
    } else if path == "/fields" {
        http::start(out, 200);
        http::field(out, "X-Mixed-Case", "1");
        http::field(out, "Connection", "close");
        http::field(out, "Keep-Alive", "timeout=5");
        http::field(out, "Proxy-Connection", "close");
        http::field(out, "Transfer-Encoding", "chunked");
        http::field(out, "Upgrade", "h2c");
        http::field(out, "Upgrades", "kept");
        http::field(out, "Content-Location", "/kept");
        http::finish(out, http::NO_TYPE, "ok");
    } else if path == "/long" {
        // More lines than h2_head_block keeps the ends of.
        http::start(out, 200);
        for i in 34 { http::field(out, str("X-F", i), "v"); }
        http::field(out, "Connection", "close");
        http::finish(out, http::NO_TYPE, "long");
    } else if starts_with(path, "/seen") {
        var line: u8[>..] = [];
        format(line, "  (handler: ", ev.req.method, " ", path, " |");
        each_split(ev.req.fields, '\n') { if it.len > 1 { format(line, " ", it[..it.len - 1]); } };
        print(line, ")");
        http::respond(out, 200, "text/plain", "seen");
    } else if path == "/trailers" {
        http::begin(out, 200, -1);
        http::field(out, "Content-Type", "application/grpc");
        http::send(out, "body");
        http::end(out, str("Grpc-Status: ", status_count, "\r\nGrpc-Message: ok\r\nConnection: x\r\n"));
        status_count++;
    } else if path == "/trailers-ok" {
        http::begin(out, 200, -1);
        http::field(out, "Content-Type", "application/grpc");
        http::send(out, "body");
        http::end(out, "Grpc-Status: 0\r\n");
    } else if path == "/trailers-as-head" {
        http::begin(out, 200, -1);
        http::field(out, "Content-Type", "application/grpc");
        http::send(out, "body");
        http::end(out, "HTTP/1.1 200 OK\r\nGrpc-Status: 0\r\n");
    } else if path == "/trailers-empty" {
        http::begin(out, 200, -1);
        http::end(out, "Grpc-Status: 5\r\n");
    } else if path == "/trailers-big" {
        var body: u8[>..] = [];
        for i in 100 { body.push(('a' + i % 26) as u8); }
        http::begin(out, 200, body.len);
        http::send(out, body);
        http::end(out, "Grpc-Status: 0\r\n");
    } else if path == "/trailers-more" {
        st.trailing = true;
        http::begin(out, 200, -1);
        http::send(out, "first ");
    } else if path == "/trailers-dropped" {
        http::begin(out, 200, -1);
        http::send(out, "x");
        http::end(out, "no colon\r\n: no name\r\n");
    } else if starts_with(path, "/drop") {
        st.dropped = true;
        http::drop_input(out);
        if path == "/drop" {
            http::begin(out, 200, -1);
            http::send(out, "first ");
        } else if path == "/drop-wait" {
            http::later(out, 1000);
        } else if path == "/drop-early" {
            http::respond(out, 200, "text/plain", "early");
        }
    } else if path == "/stall" {
        st.stalled = true;
        http::begin(out, 200, -1);
    } else if path == "/held" {
        // The head stays open until MORE's first send.
        http::begin(out, 200, -1);
        http::field(out, "X-Held", "yes");
    } else {
        http::respond(out, 404, "text/plain", "");
    }
}

fn session(c: http::Config) {
    cfg = c;
    clock = 0;
    if conns.len > 0 { http::h2_release(conns[h], streams, spill, -1, handle); }
    h = conns.alloc_index(http::h2_conn(cfg, 0));
    conn = Conn { fd: 5, state: http::OPEN, x: http::Exchange<St> { state: St { .. }, .. } };
    rbuf.clear();
    rbuf.resize(cfg.max_head, 0);
    rlen = 0;
    http::hpack_free(cenc);
    http::hpack_free(cdec);
    cenc = http::hpack_table();
    cdec = http::hpack_table();
    pending.clear();
}

// Feeds bytes to the driver, a read's worth at a time, and prints what it
// writes. ev, unless NO_EVENT, is a WAKE or TIMEOUT for stream pool index at.
// Past hold unsent, requests and bodies wait (h2_answer), and each send is
// marked. A hold of 0, the ring's for a blocked socket, is for one pass, which
// sends nothing that waits.
fn feed(bytes: const u8[:], ev_kind: u8 = http::NO_EVENT, at: i64 = -1, hold: i64 = 1 << 40) {
    var wbuf: u8[>..] = [];
    var o:    u8[>..] = [];
    var f:    u8[>..] = [];
    var p:    u8[>..] = [];
    var ck:   u8[>..] = [];
    var hf:   u8[>..] = [];
    var fbuf: u8[>..] = [];
    let nothing = http::Request { .. };
    var ev = http::Event { kind: ev_kind, req: nothing, data: "", whole: false, trailers: "" };
    var pos = 0;
    moved = false;
    loop {
        let n = min(bytes.len - pos, rbuf.len - rlen);
        copy_from(rbuf[rlen..rlen + n], bytes[pos..pos + n]);
        rlen += n;
        pos += n;
        guard conn.state == http::OPEN else { break; }
        conns[h].wrote = false;
        let rest, full, m = http::h2_answer(conn, 0, conns[h], streams, spill, rbuf, rlen, wbuf, cfg.write_buffer, hold, 1 << 40,
                                            o, f, p, ck, hf, fbuf, check::COMMON, cfg, blank, false, clock, ev, at, handle) { slot, n => true };
        if m { moved = true; }
        assert(conns[h].wrote == has_response(wbuf));
        ev.kind = http::NO_EVENT;
        rlen = rest;
        show(wbuf);
        wbuf.clear();
        if hold < 1 << 40 { print("  sent"); }
        if hold == 0 || !full && pos == bytes.len { break; }
    }
}

// Whether out, whole frames, has a HEADERS or DATA one: a response's, its
// trailers, a refusal, or 100 Continue.
fn has_response(out: const u8[:]) -> bool {
    var at = 0;
    while at < out.len {
        let kind = out[at + 3];
        if kind == http::H2_HEADERS || kind == http::H2_DATA { return true; }
        at += http::H2_HEAD + http::h2_be24(out, at);
    }
    return false;
}

fn show(out: const u8[:]) {
    pending.append(out);
    var used = 0;
    loop {
        let fr, size, err = http::h2_parse(pending[used..], http::H2_MAX_FRAME_SIZE);
        guard size > 0 else { break; }
        used += size;
        if fr.kind == http::H2_PING {
            pings++;
            continue;
        }
        if pings > 0 {
            print("  PING acknowledgments: ", pings);
            pings = 0;
        }
        if quiet && fr.kind != http::H2_GOAWAY {
            if fr.kind == http::H2_RST_STREAM {
                rsts++;
                if fr.error == http::H2_NO_ERROR { calm_rsts++; }
            }
            // Decoded, so that the table follows the server's.
            if fr.kind == http::H2_HEADERS {
                var scratch: u8[>..] = [];
                assert(http::hpack_decode(cdec, fr.data, scratch) { n, v => });
            }
            continue;
        }
        var line: u8[>..] = [];
        format(line, "  ", kind_name(fr.kind), " ", fr.stream);
        if fr.kind == http::H2_HEADERS {
            var scratch: u8[>..] = [];
            assert(http::hpack_decode(cdec, fr.data, scratch) { n, v =>
                if n != "date" { format(line, " ", n, "=", v); }
            });
        } else if fr.kind == http::H2_DATA {
            format(line, " ", fr.data.len, " '", fr.data[..min(fr.data.len, 24)], "'");
        } else if fr.kind == http::H2_RST_STREAM || fr.kind == http::H2_GOAWAY {
            format(line, " ", code_name(fr.error));
            if fr.kind == http::H2_GOAWAY { format(line, " last ", fr.last_stream); }
        } else if fr.kind == http::H2_WINDOW_UPDATE {
            format(line, " +", fr.increment);
        } else if fr.kind == http::H2_SETTINGS {
            format(line, if fr.flags & http::H2_ACK != 0 { " ACK" } else { "" }, " ", fr.len / 6, " values");
        }
        if fr.flags & http::H2_END_STREAM != 0 && (fr.kind == http::H2_DATA || fr.kind == http::H2_HEADERS) {
            line.append(" END_STREAM");
        }
        print(line);
    }
    let rest = pending.len - used;
    for i in rest { pending[i] = pending[used + i]; }
    pending.resize(rest, 0);
}

fn kind_name(k: u8) -> const u8[:] {
    match k {
        0 => "DATA", 1 => "HEADERS", 3 => "RST_STREAM", 4 => "SETTINGS", 6 => "PING",
        7 => "GOAWAY", 8 => "WINDOW_UPDATE", _ => "other",
    }
}

fn code_name(c: u32) -> const u8[:] {
    match c {
        0 => "NO_ERROR", 1 => "PROTOCOL_ERROR", 2 => "INTERNAL_ERROR", 3 => "FLOW_CONTROL_ERROR", 5 => "STREAM_CLOSED",
        6 => "FRAME_SIZE_ERROR", 7 => "REFUSED_STREAM", 8 => "CANCEL", 9 => "COMPRESSION_ERROR",
        11 => "ENHANCE_YOUR_CALM", _ => "other",
    }
}

// A client's HEADERS for path, with fields given as "name: value" lines.
fn request(out: u8[>..]&, id: i64, method: const u8[:], path: const u8[:], extra: const u8[:], end: bool) {
    var fb: u8[>..] = [];
    block_of(fb, method, path, extra);
    http::h2_write_headers(out, id, fb, end);
}

// The field block of such a request.
fn block_of(fb: u8[>..]&, method: const u8[:], path: const u8[:], extra: const u8[:]) {
    http::hpack_encode(cenc, fb, ":method", method);
    http::hpack_encode(cenc, fb, ":scheme", "http");
    http::hpack_encode(cenc, fb, ":path", path, path_how);
    http::hpack_encode(cenc, fb, ":authority", "example.test");
    each_split(extra, '\n') {
        let colon = find(it, ": ");
        if colon > 0 { http::hpack_encode(cenc, fb, it[..colon], it[colon + 2..]); }
    };
}

fn opening(out: u8[>..]&, s: http::H2Settings) {
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, s);
}

fn basics() {
    print("a GET, a HEAD, a POST gathered whole, a POST in pieces, a 404:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/", "", true);
    request(input, 3, "HEAD", "/", "", true);
    request(input, 5, "POST", "/echo", "content-length: 11", false);
    http::h2_write_data(input, 5, "hello", false);
    http::h2_write_data(input, 5, " world", true);
    feed(input);
    input.clear();
    request(input, 7, "POST", "/echo", "", false);
    var big: u8[>..] = [];
    for i in 9000 { big.push('x'); }
    http::h2_write_data(input, 7, big[..4500], false);
    http::h2_write_data(input, 7, big[4500..], true);
    request(input, 9, "GET", "/nothing", "cookie: a=1\ncookie: b=2", true);
    request(input, 11, "GET", "/cookie", "cookie: a=1\ncookie: b=2", true);
    feed(input);
}

// The MOREs handlers got.
var mores: i64 = 0;

fn streamed() {
    print("a response in pieces, through MORE:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/stream", "", true);
    feed(input);

    print("MORE only once the client's window, spent by the first piece, opens:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { initial_window_size: 6, .. });
    request(input, 1, "GET", "/stream", "", true);
    mores = 0;
    feed(input);
    print("  MOREs: ", mores);
    input.clear();
    http::h2_write_window_update(input, 1, 100);
    feed(input);
    print("  MOREs: ", mores > 0);
}

// A response http::cut ends partway: RST_STREAM with INTERNAL_ERROR after
// its first piece, and no GOAWAY, so the connection answers the next stream.
fn cut_short() {
    print("a response cut short:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/cut", "", true);
    feed(input);
    input.clear();
    request(input, 3, "GET", "/", "", true);
    feed(input);
}

fn translation() {
    print("a response's fields lowercased, HTTP/1.1's connection fields dropped, and a head held open:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/fields", "", true);
    request(input, 3, "GET", "/held", "", true);
    request(input, 5, "GET", "/long", "", true);
    feed(input);
}

// One request again and again, its block decoded until it leaves the
// server's table as it was, then kept: the next of the same bytes is the kept
// request, until another request changes the table. Each line before a
// request says whether the server holds one it may reuse.
fn repeats() {
    print("a request repeated, kept once its block leaves the table as it was, until the table changes:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    feed(input);
    let paths = ["/seen", "/seen", "/seen", "/seen?b", "/seen", "/seen"];
    for i in paths.len {
        let c = conns[h];
        print("  kept: ", kept(c.seen_block.len, c.before_count, c.seen_changes, c.dec.changes));
        input.clear();
        request(input, 2 * i + 1, "GET", paths[i], "user-agent: t\ncookie: a=1\ncookie: b=2", true);
        feed(input);
    }

    // As a client sends them, with :path unindexed: each request after the
    // first is kept, the ninth pushes out the oldest, which is then decoded
    // and kept again, and a new entry in the table drops them all.
    print("requests taken in turn, :path unindexed, kept up to the most, until the table changes:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    feed(input);
    path_how = http::HPACK_NO_INDEX;
    let turns = [1, 2, 3, 4, 5, 6, 7, 8, 1, 2, 8, 9, 1, 3, 2, 0, 4, 4];
    for i in turns.len {
        let c = conns[h];
        print("  kept: ", kept(c.seen_block.len, c.before_count, c.seen_changes, c.dec.changes));
        var path: u8[>..] = [];
        format(path, "/seen?", turns[i]);
        input.clear();
        request(input, 2 * i + 1, "GET", path, if turns[i] == 0 { "user-agent: u" } else { "user-agent: t" }, true);
        feed(input);
    }

    // A new user-agent changes the table between requests taken in turn: each
    // change drops the kept requests, and the next starts the run again, which
    // stays the size of what is kept.
    print("requests taken in turn, the table changing between them:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    feed(input);
    var id = 1;
    for round in 6 {
        for i in 4 {
            var path: u8[>..] = [];
            format(path, "/seen?", i);
            var agent: u8[>..] = [];
            if i == 0 { format(agent, "user-agent: r", round); } else { agent.append("user-agent: t"); }
            input.clear();
            request(input, id, "GET", path, agent, true);
            feed(input);
            id += 2;
        }
    }
    let c = conns[h];
    print("  older requests: ", c.before_count, " kept, a run of ", c.before.len / http::H2_BEFORE_SLOT, " slots");
    path_how = http::HPACK_INDEX;
}

// How many of a connection's kept heads or requests are in step with its
// table.
fn kept(last: i64, older: i64, changes: i64, now: i64) -> i64 {
    guard changes == now && last > 0 else { return 0; }
    return 1 + older;
}

fn flow_control() {
    print("a stream window of 10, then WINDOW_UPDATEs:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { initial_window_size: 10, .. });
    request(input, 1, "GET", "/big", "", true);
    feed(input);
    input.clear();
    http::h2_write_window_update(input, 1, 30);
    feed(input);
    input.clear();
    // The window grows by the difference when the setting changes.
    http::h2_write_settings(input, http::H2Settings { initial_window_size: 50, .. });
    feed(input);
    input.clear();
    http::h2_write_window_update(input, 1, 100);
    feed(input);
    print("padded bodies at a server stream window of 100:");
    session(http::Config { h2_stream_window: 100, .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    // 30 bytes fit in half the window and are gathered. 60 don't, so they
    // come in pieces, and with the pad length and the padding the stream's
    // WINDOW_UPDATE gives back all 80 bytes of the frame.
    request(input, 1, "POST", "/echo", "", false);
    padded(input, 1, 30);
    request(input, 3, "POST", "/echo", "", false);
    padded(input, 3, 60);
    feed(input);
    input.clear();
    http::h2_write_data(input, 1, "", true);
    http::h2_write_data(input, 3, "", true);
    feed(input);
}

// A DATA frame for stream id of n bytes and 19 of padding.
fn padded(out: u8[>..]&, id: i64, n: i64) {
    http::h2_head(out, n + 20, http::H2_DATA, http::H2_PADDED, id);
    out.push(19);
    for i in n { out.push('x'); }
    for i in 19 { out.push(0); }
}

// session, with a box and the loop's timer table, as a loop with c opens
// them, for streams that wait. The caller closes the box.
fn waits_session(c: http::Config) -> http::Box {
    session(c);
    let box, err = http::open_waiting(cfg, 0);
    assert(err.code == 0);
    conn.x.stream.later = http::MailAddress { box: box.handle, key: http::later_base(0) };
    http::timer_reset(http::wait_timers, cfg.max_waiting);
    return box;
}

// The pool index of the connection's stream id.
fn stream_at(id: i64) -> i64 {
    for k in conns[h].streams { if streams[k].id == id { return k; } }
    return -1;
}

fn waiting() {
    print("a stream that waits holds back no other:");
    let box = waits_session(http::Config { mail_slots: 2, max_waiting: 4, .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/wait", "", true);
    request(input, 3, "GET", "/", "", true);
    feed(input);
    let at = stream_at(1);
    assert(at >= 0 && streams[at].x.stream.waiting && http::wait_timers.count == 1);
    // As the loop's timed_out does.
    streams[at].x.stream.waiting = false;
    http::retire(streams[at].x.stream);
    feed("", http::TIMEOUT, at);
    http::mail_close(box);
    http::timer_reset(http::wait_timers, 0);

    // Without a box, later finds no room, and the stream doesn't wait: its
    // handler, which answered nothing, gets 500.
    print("a stream that finds no room to wait:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/wait", "", true);
    feed(input);
}

fn sent(r: i32) -> const u8[:] { if r == http::SENT { "SENT" } else if r == http::STALE { "STALE" } else { "other" } }

// An upload answered before its wait ends gives back its timer at once, though
// the stream stays for the client's window to open.
fn answered_early() {
    print("an upload answered while it waits gives back its timer:");
    let box = waits_session(http::Config { mail_slots: 2, max_waiting: 1, .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { initial_window_size: 0, .. });
    request(input, 1, "POST", "/wait-upload", "", false);
    // Past what the stream holds to give the handler whole.
    var big: u8[>..] = [];
    big.resize(9000, 'x');
    http::h2_write_data(input, 1, big, false);
    feed(input);
    print("  timers: ", http::wait_timers.count);
    input.clear();
    http::h2_write_data(input, 1, "body", true);
    feed(input);
    print("  timers: ", http::wait_timers.count, ", streams: ", conns[h].streams.len);
    http::mail_close(box);

    // Stream 3 has the only timer, and answers in the pass where stream 1,
    // which comes after it, asks for one.
    print("a timer given back goes to another stream's wait in the same pass:");
    let box2 = waits_session(http::Config { mail_slots: 2, max_waiting: 1, .. });
    input.clear();
    opening(input, http::H2Settings { initial_window_size: 0, .. });
    request(input, 1, "POST", "/wait", "", false);
    request(input, 3, "POST", "/wait-upload", "", false);
    http::h2_write_data(input, 3, big, false);
    // Just short of what reaches the handler in pieces, so that the next
    // read has both streams' calls.
    http::h2_write_data(input, 1, big[..8000], false);
    feed(input);
    print("  timers: ", http::wait_timers.count);
    input.clear();
    http::h2_write_data(input, 3, "body", true);
    http::h2_write_data(input, 1, big[..1000], false);
    feed(input);
    let one = stream_at(1);
    print("  timers: ", http::wait_timers.count, ", stream 1 waits: ", one >= 0 && streams[one].x.stream.waiting);
    http::mail_close(box2);
    http::timer_reset(http::wait_timers, 0);
}

// Streams of one connection that wait at once, with a box: each one's key is
// live until it ends, whichever waited last, and STALE after.
fn waiting_streams() {
    print("streams that wait at once, each live until it ends:");
    let box = waits_session(http::Config { h2c: true, max_conns: 4, mail_slots: 8, max_waiting: 8, .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/wait", "", true);
    request(input, 3, "GET", "/wait", "", true);
    feed(input);
    let first = conns[h].streams[0] as i64;
    let second = conns[h].streams[1] as i64;
    let a = streams[first].x.stream.later;
    let b = streams[second].x.stream.later;
    print("  live: ", http::mail_live(a), " and ", http::mail_live(b));
    // As the loop's delivered does.
    for k in [first, second] {
        streams[k].x.stream.waiting = false;
        feed("", http::WAKE, k);
        print("  then sends to streams 1 and 3: ", sent(http::mail_send(a, 0, "")), ", ", sent(http::mail_send(b, 0, "")));
    }
    http::mail_close(box);
    http::timer_reset(http::wait_timers, 0);
}

fn refusals() {
    print("upgrade, malformed requests, and too many streams:");
    session(http::Config { h2_max_streams: 2, .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/upgrade", "", true);
    request(input, 3, "GET", "/", "connection: keep-alive", true);
    request(input, 5, "GET", "/", "te: gzip", true);
    request(input, 7, "GET", "/", "Upper: case", true);
    request(input, 9, "GET", "/echo", "content-length: 3", false);
    http::h2_write_data(input, 9, "four", true);
    feed(input);
    input.clear();
    request(input, 11, "POST", "/echo", "", false);
    request(input, 13, "POST", "/echo", "", false);
    request(input, 15, "POST", "/echo", "", false);
    feed(input);
    input.clear();
    // DATA on a stream this side reset is ignored; on one never opened, it
    // ends the connection.
    http::h2_write_data(input, 15, "late", true);
    http::h2_write_data(input, 99, "never", true);
    feed(input);
}

fn field_limits() {
    print("trailers past max_head, and a :path and a :method HTTP/1.1 refuses:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    request(input, 1, "POST", "/echo", "", false);
    var big: u8[>..] = [];
    push_n(big, 'v', 9000);
    var fb: u8[>..] = [];
    http::hpack_encode(cenc, fb, "x-t", big);
    http::h2_write_headers(input, 1, fb, true);
    request(input, 3, "GET", "/a\x1b[31mb", "", true);
    request(input, 5, "GET", "a", "", true);
    request(input, 7, "G\x1b[2JET", "/", "", true);
    request(input, 9, "OPTIONS", "*", "", true);
    feed(input);
    // 32 bytes a field are counted besides its name's and value's.
    print("a head past max_head, and a :path of max_line and past it:");
    session(http::Config { max_line: 100, max_head: 4096, .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    var head = str("x-h: ");
    push_n(head, 'v', 4096);
    request(input, 1, "GET", "/", head, true);
    var target: u8[>..] = ['/'];
    push_n(target, 'p', 99);
    request(input, 3, "GET", target, "", true);
    target.push('p');
    request(input, 5, "GET", target, "", true);
    feed(input);
}

// Once what's written and not yet sent reaches hold, HEADERS and DATA wait in
// what the loop read, and only they: another frame is answered. The requests
// behind them are answered once that has gone.
fn held_back() {
    print("four GETs of 100 bytes and a PING, in one read, where 200 bytes unsent hold requests back:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    feed(input);
    input.clear();
    for i in 2 { request(input, 1 + 2 * i, "GET", "/big", "", true); }
    http::h2_write_ping(input, "12345678", false);
    for i in 2 { request(input, 5 + 2 * i, "GET", "/big", "", true); }
    feed(input, http::NO_EVENT, -1, 200);

    print("a GET that comes behind a blocked socket waits until it drains, while another stream waits:");
    let box = waits_session(http::Config { mail_slots: 2, max_waiting: 4, .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/wait", "", true);
    feed(input);
    let at = stream_at(1);
    streams[at].x.stream.waiting = false;
    input.clear();
    request(input, 3, "GET", "/", "", true);
    feed(input, http::NO_EVENT, -1, 0);
    print("  drained:");
    feed("");
    http::mail_close(box);
    http::timer_reset(http::wait_timers, 0);
}

// A GET of / with its :authority, none if empty, and with extra fields as
// request's.
fn authority(out: u8[>..]&, id: i64, auth: const u8[:], extra: const u8[:]) {
    var fb: u8[>..] = [];
    http::hpack_encode(cenc, fb, ":method", "GET");
    http::hpack_encode(cenc, fb, ":scheme", "http");
    http::hpack_encode(cenc, fb, ":path", "/");
    if auth.len > 0 { http::hpack_encode(cenc, fb, ":authority", auth); }
    each_split(extra, '\n') {
        let colon = find(it, ": ");
        if colon > 0 { http::hpack_encode(cenc, fb, it[..colon], it[colon + 2..]); }
    };
    http::h2_write_headers(out, id, fb, true);
}

fn host_and_length() {
    print("content-length 0, +0, -0, then :authority and host x:443, u@x, x/y, then host y alone, and neither:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    var id = 1;
    for v in ["0", "+0", "-0"] {
        authority(input, id, "x", str("content-length: ", v));
        id += 2;
    }
    for v in ["x:443", "u@x", "x/y"] {
        authority(input, id, v, "");
        authority(input, id + 2, "", str("host: ", v));
        id += 4;
    }
    authority(input, id, "", "host: y");
    authority(input, id + 2, "", "");
    feed(input);

    // Three times each: a block is kept for reuse once it leaves the table
    // as it was, and a refused one must not be.
    print(":authority x with host x, X, y, and x:80, and no :authority with two hosts, three times each:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    feed(input);
    id = 1;
    let hosts = ["host: x", "host: X", "host: y", "host: x:80", "host: x\nhost: x"];
    for i in 3 * hosts.len {
        input.clear();
        authority(input, id, if i < 12 { "x" } else { "" }, hosts[i / 3]);
        feed(input);
        id += 2;
    }
}

// A CONNECT with its other pseudo-header fields as "name: value" lines.
fn connect(out: u8[>..]&, id: i64, pseudo: const u8[:], end: bool) {
    var fb: u8[>..] = [];
    http::hpack_encode(cenc, fb, ":method", "CONNECT");
    each_split(pseudo, '\n') {
        let colon = find(it, ": ");
        if colon > 0 { http::hpack_encode(cenc, fb, it[..colon], it[colon + 2..]); }
    };
    http::h2_write_headers(out, id, fb, end);
}

fn connects() {
    print("CONNECT three times, then with a body to come, and a GET:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    for id in [1, 3, 5] { connect(input, id, ":authority: x:443", true); }
    connect(input, 7, ":authority: x:443", false);
    http::h2_write_data(input, 7, "body", true);
    request(input, 9, "GET", "/seen", "", true);
    feed(input);
    print("CONNECT with a :path, with a :scheme, with neither and no :authority, and with u@x, then a GET:");
    input.clear();
    let bad = [":authority: x:443\n:path: /", ":authority: x:443\n:scheme: http", "", ":authority: u@x"];
    for i in bad.len { connect(input, 11 + 2 * i, bad[i], true); }
    request(input, 19, "GET", "/seen", "", true);
    feed(input);
}

// HEADERS for stream id that depends on itself, padded by 3 bytes, with fb's
// first bytes in it and any others in a CONTINUATION.
fn own_parent(out: u8[>..]&, id: i64, fb: const u8[:], end: bool, first: i64) {
    var flags = http::H2_PRIORITY_FLAG | http::H2_PADDED;
    if end { flags |= http::H2_END_STREAM; }
    if first == fb.len { flags |= http::H2_END_HEADERS; }
    http::h2_head(out, 1 + 5 + first + 3, http::H2_HEADERS, flags, id);
    out.push(3);
    http::h2_put32(out, id);
    out.push(15);
    out.append(fb[..first]);
    out.append("\0\0\0");
    guard first < fb.len else { return; }
    http::h2_head(out, fb.len - first, http::H2_CONTINUATION, http::H2_END_HEADERS, id);
    out.append(fb[first..]);
}

// A HEADERS that depends on itself is a stream error, but its block changes
// the HPACK table as any other's: the next request's user is an index to what
// the refused one added.
fn self_dependent() {
    print("HEADERS that depend on themselves, whole and then with a CONTINUATION, each before a request with its fields:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/seen", "user: alice", true);
    let users = ["user: bob", "user: carol"];
    for i in users.len {
        var fb: u8[>..] = [];
        block_of(fb, "GET", "/seen", users[i]);
        own_parent(input, 4 * i + 3, fb, true, if i == 0 { fb.len } else { 4 });
        request(input, 4 * i + 5, "GET", "/seen", users[i], true);
    }
    feed(input);

    print("one without END_STREAM, whose DATA is ignored, then trailers:");
    input.clear();
    var fb: u8[>..] = [];
    block_of(fb, "POST", "/echo", "user: dave");
    own_parent(input, 11, fb, false, fb.len);
    http::h2_write_data(input, 11, "body", true);
    for cut in [0, 1] {
        let id = 13 + 2 * cut;
        request(input, id, "POST", "/echo", "", false);
        fb.clear();
        http::hpack_encode(cenc, fb, "x-sum", str("erin", cut));
        own_parent(input, id, fb, true, fb.len - cut);
    }
    request(input, 17, "GET", "/seen", "user: dave\nx-sum: erin0\nx-sum: erin1", true);
    feed(input);

    // Literals only, so that the request is one the server would keep.
    print("one whose block leaves the table as it was, then the same block without the dependency, twice:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    path_how = http::HPACK_NO_INDEX;
    request(input, 1, "GET", "/seen", "", true);
    feed(input);
    for id in [3, 5, 7, 9] {
        input.clear();
        fb.clear();
        block_of(fb, "GET", "/seen?b", "");
        if id == 3 || id == 7 { own_parent(input, id, fb, true, fb.len); }
        else { http::h2_write_headers(input, id, fb, true); }
        feed(input);
        let c = conns[h];
        print("  kept: ", kept(c.seen_block.len, c.before_count, c.seen_changes, c.dec.changes));
    }
    path_how = http::HPACK_INDEX;

    print("one past the most streams, then one after the client's GOAWAY:");
    session(http::Config { h2_max_streams: 1, .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "POST", "/seen", "", false);
    fb.clear();
    block_of(fb, "GET", "/seen", "user: frank");
    own_parent(input, 3, fb, true, fb.len);
    http::h2_write_data(input, 1, "", true);
    feed(input);
    input.clear();
    request(input, 5, "GET", "/seen", "user: frank", true);
    feed(input);
    input.clear();
    http::h2_write_goaway(input, 0, http::H2_NO_ERROR);
    fb.clear();
    block_of(fb, "GET", "/seen", "user: grace");
    own_parent(input, 7, fb, true, fb.len);
    let before = conns[h].dec.changes;
    feed(input);
    print("  entries added: ", conns[h].dec.changes - before);

    for cut in [0, 1] {
        print("one whose block doesn't decode", if cut > 0 { ", with a CONTINUATION:" } else { ":" });
        session(http::Config { .. });
        input.clear();
        opening(input, http::H2Settings { .. });
        // An index past the table's end.
        own_parent(input, 1, "\x82\xfe", true, 2 - cut);
        feed(input);
    }
}

// A body without a content-length, its length known only at its end, is
// gathered up to the handler's limit as HTTP/1.1's chunked body is, and
// refused with 413 past it.
fn unknown_length() {
    for n in [GATHER_LIMIT, GATHER_LIMIT + 1] {
        print("a body of ", n, " bytes without a content-length, gathered:");
        session(http::Config { .. });
        var input: u8[>..] = [];
        opening(input, http::H2Settings { .. });
        request(input, 1, "POST", "/gather", "", false);
        var body: u8[>..] = [];
        for i in n { body.push(('a' + i % 26) as u8); }
        var at = 0;
        while at < n {
            let end = min(at + 16384, n);
            http::h2_write_data(input, 1, body[at..end], end == n);
            at = end;
        }
        feed(input);
    }
}

// A gathered body is promised its bytes as they arrive: one that outgrows
// the worker's budget partway gets 503, and the stream ends with RST_STREAM
// NO_ERROR, as the rest isn't wanted.
fn budget_partway() {
    print("a body of 60000 bytes past a gather budget of 20000:");
    http::gather_budget(20000);
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    request(input, 1, "POST", "/gather", "content-length: 60000", false);
    var body: u8[>..] = [];
    body.resize(60000, 'a');
    var at = 0;
    while at < body.len {
        let end = min(at + 16384, body.len);
        http::h2_write_data(input, 1, body[at..end], end == body.len);
        at = end;
        // The first piece fits, and is held.
        if at == 16384 {
            feed(input);
            input.clear();
            print("  the first 16384 bytes: ", http::gather_promised, " promised");
        }
    }
    feed(input);
    print("  promised after: ", http::gather_promised);
    http::gather_budget(http::GATHER_BUDGET);
}

// A body whose END_STREAM comes short of its content-length resets its
// stream, and the handler, called before, gets CLOSED once: what it gathered
// goes back to the worker's budget.
fn short_bodies() {
    for gathered in [true, false] {
        let path = if gathered { "/gather" } else { "/echo" };
        print("a body of 20000 bytes for a content-length of 60000, ", path, ":");
        session(http::Config { .. });
        var input: u8[>..] = [];
        opening(input, http::H2Settings { .. });
        request(input, 1, "POST", path, "content-length: 60000", false);
        var body: u8[>..] = [];
        body.resize(20000, 'a');
        http::h2_write_data(input, 1, body[..16384], false);
        http::h2_write_data(input, 1, body[16384..], true);
        feed(input);
        print("  promised after: ", http::gather_promised);
    }
}

// A stream answered and closed within its REQUEST call gives its runs back
// to the spill pool once: freed twice, the pool handed the next stream's
// body run out over its request's fields. First in main, so that the pool
// starts empty.
fn closed_in_call() {
    print("a stream closed in its REQUEST call, then a body past what's gathered:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    request(input, 1, "POST", "/echo", "content-length: 11", false);
    http::h2_write_data(input, 1, "hello world", true);
    request(input, 3, "POST", "/seen", "content-length: 9000", false);
    var big: u8[>..] = [];
    for i in 4500 { big.push('x'); }
    http::h2_write_data(input, 3, big, false);
    http::h2_write_data(input, 3, big, true);
    feed(input);
}

fn expectations() {
    print("100-continue, another expectation, and a handler that ends keep-alive:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    request(input, 1, "POST", "/echo", "expect: 100-continue", false);
    request(input, 3, "POST", "/echo", "expect: something", false);
    feed(input);
    input.clear();
    http::h2_write_data(input, 1, "body", true);
    request(input, 5, "GET", "/close", "", true);
    feed(input);
    // After the GOAWAY, a new stream is ignored.
    input.clear();
    request(input, 7, "GET", "/", "", true);
    feed(input);
}

// Up to n streams, of what F writes for each, read one at a time until the
// connection ends, and what they left of the budget for resets. A stream
// that asks to wait has room to.
fn resets_left<F>(n: i64, max_streams: i64 = 100) {
    let box = waits_session(http::Config { h2_max_streams: max_streams, mail_slots: 2, max_waiting: 1024, .. });
    quiet = true;
    rsts = 0;
    closes = 0;
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    feed(input);
    for i in n {
        guard conn.state == http::OPEN else { break; }
        input.clear();
        F(&input, 2 * i + 1);
        feed(input);
    }
    quiet = false;
    print("  RST_STREAMs ", rsts, ", CLOSED calls ", closes, ", budget left ", conns[h].resets, " of ", http::H2_RESET_BURST);
    http::mail_close(box);
    http::timer_reset(http::wait_timers, 0);
}

fn floods() {
    print("1001 PINGs:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    for i in 1001 { http::h2_write_ping(input, "12345678", false); }
    feed(input);

    print("600 streams opened and reset before an answer:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    for i in 600 {
        request(input, 1 + 2 * i, "POST", "/echo", "", false);
        http::h2_write_rst_stream(input, 1 + 2 * i, http::H2_CANCEL);
    }
    feed(input);

    print("600 waiting streams, each reset for the client's WINDOW_UPDATE of 0:");
    resets_left(600) { out, id =>
        request(out, id, "GET", "/wait", "", true);
        http::h2_write_window_update(out, id, 0);
    };
    print("600 requests, each answered, then reset by the client:");
    resets_left(600) { out, id =>
        request(out, id, "GET", "/", "", true);
        http::h2_write_rst_stream(out, id, http::H2_CANCEL);
    };
    print("600 malformed requests:");
    resets_left(600) { out, id => request(out, id, "GET", "a", "", true); };
    print("resets that spend nothing: an answer before the body's end, a stream past the most, a handler that stalls:");
    var piece: u8[>..] = [];
    push_n(piece, 'x', 8500);
    resets_left(3) { out, id =>
        request(out, id, "POST", "/cookie", "content-length: 9000", false);
        http::h2_write_data(out, id, piece, false);
    };
    resets_left(3, 1) { out, id => request(out, id, "POST", "/echo", "", false); };
    resets_left(3) { out, id => request(out, id, "GET", "/stall", "", true); };

    print("a field block grown past its limit through CONTINUATIONs:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    http::h2_head(input, 1, http::H2_HEADERS, 0, 1);
    input.push(0x82);
    var junk: u8[>..] = [];
    for i in 16384 { junk.push(0x82); }
    for i in 3 {
        http::h2_head(input, junk.len, http::H2_CONTINUATION, 0, 1);
        input.append(junk);
    }
    feed(input);

    print("empty CONTINUATIONs:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    http::h2_head(input, 1, http::H2_HEADERS, 0, 1);
    input.push(0x82);
    for i in 1001 { http::h2_head(input, 0, http::H2_CONTINUATION, 0, 1); }
    feed(input);
}

// Feeds input, prints what the server writes and whether a stream moved, and
// clears input.
fn step(what: const u8[:], input: u8[>..]&) {
    feed(input);
    input.clear();
    if pings > 0 {
        print("  PING acknowledgments: ", pings);
        pings = 0;
    }
    print("  ", what, ": ", if moved { "moved" } else { "not moved" });
}

fn moves() {
    print("what moves a stream: the preface, HEADERS, DATA in and out; not PING, SETTINGS, CONTINUATION, or output a closed window holds:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { initial_window_size: 0, .. });
    step("the preface", input);
    request(input, 1, "POST", "/echo", "", false);
    step("HEADERS", input);
    var body: u8[>..] = [];
    for i in 9000 { body.push('x'); }
    http::h2_write_data(input, 1, body, false);
    step("DATA past what's gathered", input);
    http::h2_write_ping(input, "12345678", false);
    step("a PING", input);
    http::h2_write_settings(input, http::H2Settings { initial_window_size: 0, .. });
    step("SETTINGS", input);
    http::h2_write_window_update(input, 0, 1000);
    step("a connection WINDOW_UPDATE", input);
    request(input, 3, "GET", "/big", "", true);
    step("a GET whose body the window of 0 holds", input);
    http::h2_write_ping(input, "12345678", false);
    step("a PING", input);
    http::h2_write_window_update(input, 3, 40);
    step("a WINDOW_UPDATE that releases DATA", input);
    http::h2_head(input, 1, http::H2_HEADERS, 0, 5);
    input.push(0x82);
    step("a HEADERS without END_HEADERS", input);
    http::h2_head(input, 1, http::H2_CONTINUATION, 0, 5);
    input.push(0x84);
    step("a CONTINUATION", input);
}

// Trailers go as HEADERS with END_STREAM after the body's DATA, which then
// carries none, encoded as they're written. Each line before a request says
// whether the server's kept response head may be reused.
fn trailers() {
    print("trailers after a body, with none, after MORE, for HEAD, and with every line dropped:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    request(input, 1, "POST", "/trailers", "content-type: application/grpc", true);
    request(input, 3, "GET", "/trailers-empty", "", true);
    request(input, 5, "GET", "/trailers-more", "", true);
    request(input, 7, "HEAD", "/trailers", "", true);
    request(input, 9, "GET", "/trailers-dropped", "", true);
    feed(input);

    print("trailers among reused heads, each changing the HPACK table:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    feed(input);
    let paths = ["/", "/", "/", "/trailers", "/", "/", "/trailers", "/trailers", "/"];
    for i in paths.len {
        let c = conns[h];
        print("  reuse: ", kept(c.replay_head.len, c.older_count, c.replay_changes, c.enc.changes));
        input.clear();
        request(input, 2 * i + 1, "GET", paths[i], "", true);
        feed(input);
    }

    print("the same trailers again, kept beside the head, and lines that start as a head does, not kept:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    feed(input);
    let same = ["/trailers-ok", "/trailers-ok", "/trailers-ok", "/trailers-as-head", "/trailers-as-head"];
    for i in same.len {
        let c = conns[h];
        print("  reuse: ", kept(c.replay_head.len, c.older_count, c.replay_changes, c.enc.changes));
        input.clear();
        request(input, 2 * i + 1, "GET", same[i], "", true);
        feed(input);
    }

    print("trailers held behind a stream window of 10, while another stream's go first:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { initial_window_size: 10, .. });
    request(input, 1, "GET", "/trailers-big", "", true);
    request(input, 3, "GET", "/trailers", "", true);
    feed(input);
    input.clear();
    http::h2_write_window_update(input, 1, 100);
    request(input, 5, "GET", "/trailers", "", true);
    feed(input);
}

// Trailers in flight when the server reset their stream are decoded, for the
// HPACK table, and dropped: whole, and with their CONTINUATION after the
// reset. The request after each has the field they added to the table.
fn late_trailers() {
    print("trailers after the server reset their stream, whole and with a CONTINUATION after the reset:");
    let box = waits_session(http::Config { mail_slots: 2, max_waiting: 2, .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    // Past what's gathered, so that / answers before the body's end.
    var big: u8[>..] = [];
    big.resize(9000, 'x');
    request(input, 1, "POST", "/", "", false);
    http::h2_write_data(input, 1, big, false);
    feed(input);
    input.clear();
    var fb: u8[>..] = [];
    http::hpack_encode(cenc, fb, "x-sum", "one");
    http::h2_write_headers(input, 1, fb, true);
    request(input, 3, "GET", "/seen", "x-sum: one", true);
    feed(input);
    // Stream 5 waits with its body open, and answers at WAKE, which comes
    // between its trailers' HEADERS and CONTINUATION.
    input.clear();
    request(input, 5, "POST", "/wait-upload", "", false);
    http::h2_write_data(input, 5, big, false);
    fb.clear();
    http::hpack_encode(cenc, fb, "x-sum", "two");
    http::h2_head(input, 1, http::H2_HEADERS, http::H2_END_STREAM, 5);
    input.push(fb[0]);
    feed(input);
    let at = stream_at(5);
    streams[at].x.stream.waiting = false;
    feed("", http::WAKE, at);
    input.clear();
    http::h2_head(input, fb.len - 1, http::H2_CONTINUATION, http::H2_END_HEADERS, 5);
    input.append(fb[1..]);
    request(input, 7, "GET", "/seen", "x-sum: two", true);
    feed(input);
    http::mail_close(box);
    http::timer_reset(http::wait_timers, 0);

    // Each block dropped spends what a reset does.
    print("trailers repeated on a reset stream, until the budget for resets is spent:");
    input.clear();
    fb.clear();
    http::hpack_encode(cenc, fb, "x-sum", "one");
    for i in 600 { http::h2_write_headers(input, 1, fb, true); }
    quiet = true;
    feed(input);
    quiet = false;

    print("trailers that don't decode, for a reset stream:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "POST", "/", "", false);
    http::h2_write_data(input, 1, big, false);
    // Index 0, which no field has.
    http::h2_write_headers(input, 1, [0x80 as u8], true);
    feed(input);
}

// As a loop's sweep at ms: marks the streams flow control holds, and drives
// the connection if one has been held for write_ms.
fn sweep_at(ms: i64) {
    clock = ms;
    print("  sweep at ", ms);
    guard http::h2_stalled(conns[h], streams, clock, cfg.write_ms, false, 0) else { return; }
    feed("");
}

// A stream that flow control holds, with DATA waiting or MORE to offer, is
// reset write_ms after a sweep first finds it so, if no DATA of its own went
// meanwhile, as HTTP/1.1's write_ms closes a connection.
fn stalls() {
    print("held at a window of 0: a response begun, and one written whole, reset at write_ms:");
    session(http::Config { write_ms: 1000, .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { initial_window_size: 0, .. });
    request(input, 1, "GET", "/stream", "", true);
    request(input, 3, "GET", "/big", "", true);
    feed(input);
    sweep_at(0);
    sweep_at(999);
    sweep_at(1000);

    print("DATA that a WINDOW_UPDATE lets go starts the time again:");
    session(http::Config { write_ms: 1000, .. });
    input.clear();
    opening(input, http::H2Settings { initial_window_size: 0, .. });
    request(input, 1, "GET", "/big", "", true);
    feed(input);
    sweep_at(0);
    clock = 900;
    input.clear();
    http::h2_write_window_update(input, 1, 10);
    feed(input);
    sweep_at(1000);
    sweep_at(1999);
    sweep_at(2000);

    print("the connection's window spent, the stream's open:");
    session(http::Config { write_ms: 1000, .. });
    input.clear();
    opening(input, http::H2Settings { initial_window_size: http::H2_MAX_WINDOW, .. });
    request(input, 1, "GET", "/huge", "", true);
    feed(input);
    sweep_at(0);
    sweep_at(1000);

    print("a stream window SETTINGS made negative:");
    session(http::Config { write_ms: 1000, .. });
    input.clear();
    opening(input, http::H2Settings { initial_window_size: 3, .. });
    request(input, 1, "GET", "/stream", "", true);
    feed(input);
    input.clear();
    http::h2_write_settings(input, http::H2Settings { initial_window_size: 0, .. });
    feed(input);
    print("  stream window: ", streams[stream_at(1)].send_window);
    sweep_at(0);
    sweep_at(1000);

    print("not reset: a stream that waits with nothing unsent:");
    var box = waits_session(http::Config { write_ms: 1000, mail_slots: 2, max_waiting: 2, .. });
    input.clear();
    opening(input, http::H2Settings { initial_window_size: 0, .. });
    request(input, 1, "GET", "/wait-open", "", true);
    feed(input);
    sweep_at(0);
    sweep_at(5000);
    print("  streams: ", conns[h].streams.len);
    http::mail_close(box);
    http::timer_reset(http::wait_timers, 0);

    // The WAKE goes first, and its DATA waits too, so the stream is reset
    // after it, and owes no CLOSED.
    print("a WAKE in the pass that resets the stream:");
    box = waits_session(http::Config { write_ms: 1000, mail_slots: 2, max_waiting: 2, .. });
    input.clear();
    opening(input, http::H2Settings { initial_window_size: 0, .. });
    request(input, 1, "GET", "/spill-wait", "", true);
    feed(input);
    sweep_at(0);
    clock = 1000;
    assert(http::h2_stalled(conns[h], streams, clock, cfg.write_ms, false, 0));
    var at = stream_at(1);
    let a = streams[at].x.stream.later;
    streams[at].x.stream.waiting = false;
    feed("", http::WAKE, at);
    print("  streams: ", conns[h].streams.len, ", a send to its address: ", sent(http::mail_send(a, 0, "")));
    http::mail_close(box);
    http::timer_reset(http::wait_timers, 0);

    print("one in a later_reply wait: CLOSED, where later waits not, and its addresses stale:");
    box = waits_session(http::Config { write_ms: 1000, mail_slots: 2, max_waiting: 2, .. });
    input.clear();
    opening(input, http::H2Settings { initial_window_size: 0, .. });
    request(input, 1, "GET", "/spill-reply", "", true);
    feed(input);
    at = stream_at(1);
    let own = streams[at].x.stream.later;
    sweep_at(0);
    sweep_at(1000);
    print("  timers: ", http::wait_timers.count, ", sends to its reply and own addresses: ",
          sent(http::mail_send(reply_to, 0, "")), ", ", sent(http::mail_send(own, 0, "")));
    http::mail_close(box);
    http::timer_reset(http::wait_timers, 0);

    // 8 a pass. Late DATA for the first is ignored after all 17 are reset.
    print("17 due at once, the first with its body open: 8 reset a pass, and late DATA for the first ignored:");
    session(http::Config { write_ms: 1000, .. });
    input.clear();
    opening(input, http::H2Settings { initial_window_size: 0, .. });
    var big: u8[>..] = [];
    big.resize(9000, 'x');
    request(input, 1, "POST", "/big", "", false);
    http::h2_write_data(input, 1, big, false);
    for i in 16 { request(input, 3 + 2 * i, "GET", "/big", "", true); }
    quiet = true;
    rsts = 0;
    closes = 0;
    feed(input);
    sweep_at(0);
    for ms in [1000, 2000] {
        sweep_at(ms);
        print("  resets: ", rsts);
    }
    sweep_at(3000);
    input.clear();
    http::h2_write_data(input, 1, "late", true);
    feed(input);
    print("  resets: ", rsts, ", CLOSED: ", closes, ", streams: ", conns[h].streams.len);
    quiet = false;
    input.clear();
    request(input, 35, "GET", "/", "", true);
    feed(input);
}

// drop_input: a body dropped at the REQUEST that ends its gathering, with a
// response begun, gets MORE in the same pass, with no BODY for the pieces
// gathered, and a reset with NO_ERROR after the response. One dropped while
// it waits takes DATA past max_body with no reset, nor a WINDOW_UPDATE for
// the stream, and gets no END at its trailers; its WAKE answers. One that
// answers nothing gets 500.
fn dropped() {
    print("a body dropped at REQUEST, the response begun:");
    let box = waits_session(http::Config { mail_slots: 2, max_waiting: 4, max_body: 30000, .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    request(input, 1, "POST", "/drop", "", false);
    var big: u8[>..] = [];
    big.resize(6000, 'x');
    http::h2_write_data(input, 1, big, false);
    http::h2_write_data(input, 1, big, false);
    feed(input);
    print("  streams: ", conns[h].streams.len);

    print("a body dropped while the stream waits, past max_body, with trailers:");
    input.clear();
    request(input, 3, "POST", "/drop-wait", "", false);
    big.resize(10000, 'x');
    for i in 4 { http::h2_write_data(input, 3, big, false); }
    padded(input, 3, 1000);
    var fb: u8[>..] = [];
    http::hpack_encode(cenc, fb, "grpc-status", "0");
    http::h2_write_headers(input, 3, fb, true);
    feed(input);
    let at = stream_at(3);
    assert(at >= 0 && streams[at].x.stream.waiting && streams[at].held.len == 0 && streams[at].trailers.len == 0);
    // As the loop's delivered does.
    streams[at].x.stream.waiting = false;
    feed("", http::WAKE, at);
    print("  streams: ", conns[h].streams.len, ", timers: ", http::wait_timers.count);

    print("a body dropped with no answer:");
    input.clear();
    request(input, 5, "POST", "/drop-none", "", false);
    http::h2_write_data(input, 5, big, false);
    feed(input);
    print("  streams: ", conns[h].streams.len);
    http::mail_close(box);
    http::timer_reset(http::wait_timers, 0);
}

// A wait that takes the body, then holds it (hold_input) at a piece: the DATA
// after it is held, with no stream WINDOW_UPDATE for it, while the connection
// gives its credit back and another stream gets its BODY. At the WAKE that
// takes the body again, the held DATA comes as one BODY, then the END that
// came while it was held. A held body past max_body is refused with 413.
fn held_upload() {
    print("a taken body held at its first piece:");
    let box = waits_session(http::Config { mail_slots: 2, max_waiting: 4, h2_conn_window: 65535, max_body: 50000, .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    request(input, 1, "POST", "/wait-hold", "", false);
    // Past what the stream gathers before its REQUEST.
    var big: u8[>..] = [];
    big.resize(15000, 'x');
    http::h2_write_data(input, 1, big[..9000], false);
    feed(input);
    print("  then 30000 bytes held, 39000 in all, past half the stream's window:");
    input.clear();
    http::h2_write_data(input, 1, big, false);
    http::h2_write_data(input, 1, big, false);
    feed(input);
    let at = stream_at(1);
    print("  held: ", streams[at].held.len);
    print("  another stream's body:");
    input.clear();
    request(input, 3, "POST", "/echo", "", false);
    http::h2_write_data(input, 3, big[..9000], true);
    feed(input);
    print("  the held stream's END_STREAM, held too:");
    input.clear();
    http::h2_write_data(input, 1, "", true);
    feed(input);
    // As the loop's delivered does.
    streams[at].x.stream.waiting = false;
    feed("", http::WAKE, at);
    print("  streams: ", conns[h].streams.len, ", timers: ", http::wait_timers.count);

    print("a held body past max_body:");
    input.clear();
    request(input, 5, "POST", "/wait-hold", "", false);
    http::h2_write_data(input, 5, big[..9000], false);
    feed(input);
    input.clear();
    for i in 3 { http::h2_write_data(input, 5, big, false); }
    feed(input);
    print("  streams: ", conns[h].streams.len, ", timers: ", http::wait_timers.count);
    http::mail_close(box);
    http::timer_reset(http::wait_timers, 0);
}

// Feeds 17 uploads to /drop-early, quietly, from stream first on, each past
// what's gathered, so that each is answered and reset before its end.
fn early_uploads(first: i64, big: const u8[:]) {
    var input: u8[>..] = [];
    for i in 17 {
        request(input, first + 2 * i, "POST", "/drop-early", "", false);
        http::h2_write_data(input, first + 2 * i, big, false);
    }
    quiet = true;
    rsts = 0;
    calm_rsts = 0;
    feed(input);
    quiet = false;
    print("  resets: ", rsts, ", with NO_ERROR: ", calm_rsts, ", streams: ", conns[h].streams.len);
}

// Frames in flight for a stream the server reset are ignored however many it
// has reset since (RFC 9113 §5.1): DATA is taken from the connection's window
// and its credit kept to give back, with no WINDOW_UPDATE for the stream and
// no call to its handler, and trailers are decoded, for the HPACK table, and
// dropped. Resets come out of id order too. A stream that closed otherwise
// above the highest reset still ends the connection, as do HEADERS without
// END_STREAM below it, DATA for an even stream, and a frame in error on an
// idle one. An empty DATA with END_STREAM spends from the control budget. A
// client's GOAWAY is answered with one, and a stream opened after the
// server's GOAWAY is ignored, or refused if its HEADERS came before it.
fn late_frames() {
    print("17 uploads answered early and dropped, then DATA and trailers in flight for the first ones:");
    session(http::Config { .. });
    var input: u8[>..] = [];
    opening(input, http::H2Settings { .. });
    feed(input);
    var big: u8[>..] = [];
    big.resize(9000, 'x');
    early_uploads(1, big);
    let window = conns[h].recv_window;
    let taken = conns[h].taken;
    input.clear();
    padded(input, 1, 1000);
    http::h2_write_data(input, 1, "late", false);
    feed(input);
    print("  padded DATA and DATA for stream 1: connection window -", window - conns[h].recv_window,
          ", credit to give back +", conns[h].taken - taken);
    input.clear();
    var fb: u8[>..] = [];
    http::hpack_encode(cenc, fb, "x-sum", "one");
    http::h2_write_headers(input, 1, fb, true);
    request(input, 35, "GET", "/seen", "x-sum: one", true);
    feed(input);
    print("  trailers for stream 3 with a CONTINUATION:");
    input.clear();
    fb.clear();
    http::hpack_encode(cenc, fb, "x-sum", "two");
    http::h2_head(input, 1, http::H2_HEADERS, http::H2_END_STREAM, 3);
    input.push(fb[0]);
    http::h2_head(input, fb.len - 1, http::H2_CONTINUATION, http::H2_END_HEADERS, 3);
    input.append(fb[1..]);
    request(input, 37, "GET", "/seen", "x-sum: two", true);
    feed(input);

    print("resets out of id order: stream 1 waits while 3 to 35 are reset, then is reset itself:");
    let box = waits_session(http::Config { mail_slots: 2, max_waiting: 2, .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "POST", "/wait-upload", "", false);
    http::h2_write_data(input, 1, big, false);
    feed(input);
    early_uploads(3, big);
    var at = stream_at(1);
    // As the loop's delivered does.
    streams[at].x.stream.waiting = false;
    feed("", http::WAKE, at);
    print("  DATA in flight for streams 3, 35, and 1, then a GET:");
    input.clear();
    for id in [3, 35, 1] { http::h2_write_data(input, id, "late", true); }
    request(input, 37, "GET", "/", "", true);
    feed(input);
    http::mail_close(box);
    http::timer_reset(http::wait_timers, 0);

    print("18 streams refused past h2_max_streams, then DATA and trailers in flight for the first:");
    let box2 = waits_session(http::Config { h2_max_streams: 1, mail_slots: 2, max_waiting: 2, .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/wait", "", true);
    feed(input);
    input.clear();
    for i in 18 {
        request(input, 3 + 2 * i, "POST", "/echo", "", false);
        http::h2_write_data(input, 3 + 2 * i, "body", false);
    }
    quiet = true;
    rsts = 0;
    feed(input);
    quiet = false;
    print("  resets: ", rsts);
    input.clear();
    http::h2_write_data(input, 3, "late", false);
    fb.clear();
    http::hpack_encode(cenc, fb, "x-sum", "three");
    http::h2_write_headers(input, 3, fb, true);
    feed(input);
    at = stream_at(1);
    streams[at].x.stream.waiting = false;
    feed("", http::WAKE, at);
    input.clear();
    request(input, 39, "GET", "/seen", "x-sum: three", true);
    feed(input);
    http::mail_close(box2);
    http::timer_reset(http::wait_timers, 0);

    print("a stream closed without a reset, below the highest reset, then one above it:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/", "", true);
    request(input, 3, "POST", "/drop-early", "", false);
    http::h2_write_data(input, 3, big, false);
    request(input, 5, "GET", "/", "", true);
    feed(input);
    print("  DATA for stream 1, ignored:");
    input.clear();
    http::h2_write_data(input, 1, "late", true);
    feed(input);
    print("  DATA for stream 5:");
    input.clear();
    http::h2_write_data(input, 5, "late", true);
    feed(input);

    print("a stream the client reset, above the highest reset:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "POST", "/drop-early", "", false);
    http::h2_write_data(input, 1, big, false);
    request(input, 3, "POST", "/echo", "", false);
    http::h2_write_data(input, 3, "body", false);
    http::h2_write_rst_stream(input, 3, http::H2_CANCEL);
    feed(input);
    print("  DATA for stream 3:");
    input.clear();
    http::h2_write_data(input, 3, "late", true);
    feed(input);

    print("below the highest reset, DATA for a stream never opened is ignored, and HEADERS without END_STREAM there end the connection:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/", "", true);
    request(input, 5, "POST", "/drop-early", "", false);
    http::h2_write_data(input, 5, big, false);
    feed(input);
    input.clear();
    http::h2_write_data(input, 3, "late", true);
    feed(input);
    print("  HEADERS for stream 3:");
    input.clear();
    request(input, 3, "GET", "/", "", false);
    feed(input);

    print("DATA for an even stream below the highest reset, which is idle:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/", "", true);
    request(input, 3, "POST", "/drop-early", "", false);
    http::h2_write_data(input, 3, big, false);
    http::h2_write_data(input, 2, "even", true);
    feed(input);

    print("a PRIORITY of 4 bytes for an idle stream ends the connection, with no RST_STREAM:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    http::h2_head(input, 4, http::H2_PRIORITY, 0, 99);
    for i in 4 { input.push(0); }
    feed(input);
    print("  and one for stream 2, after stream 5 opened, which leaves it idle:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 5, "GET", "/", "", true);
    http::h2_head(input, 4, http::H2_PRIORITY, 0, 2);
    for i in 4 { input.push(0); }
    feed(input);
    print("  one of 5 bytes is taken, and the stream opens after it:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    http::h2_head(input, 5, http::H2_PRIORITY, 0, 1);
    for i in 4 { input.push(0); }
    input.push(15);
    request(input, 1, "GET", "/", "", true);
    feed(input);

    print("a reset of a stream opened after the GOAWAY leaves the mark, and a closed stream's DATA ends the connection:");
    let box4 = waits_session(http::Config { mail_slots: 2, max_waiting: 2, .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/wait", "", true);
    request(input, 3, "GET", "/", "", true);
    http::h2_write_goaway(input, 0, http::H2_NO_ERROR);
    request(input, 5, "POST", "/echo", "", false);
    http::h2_write_window_update(input, 5, 0);
    feed(input);
    input.clear();
    http::h2_write_data(input, 3, "late", true);
    feed(input);
    http::mail_close(box4);
    http::timer_reset(http::wait_timers, 0);

    print("a WINDOW_UPDATE of 0 for an idle stream ends the connection, with no RST_STREAM:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    http::h2_write_window_update(input, 99, 0);
    feed(input);

    print("a stream refused for want of keys, then its DATA, ignored:");
    session(http::Config { max_conns: (1 << 20) - 1, .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "POST", "/echo", "", false);
    feed(input);
    input.clear();
    http::h2_write_data(input, 1, "late", true);
    feed(input);
    print("  open: ", conn.state == http::OPEN);

    print("empty DATA with END_STREAM for a reset stream, past the control budget:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "POST", "/drop-early", "", false);
    http::h2_write_data(input, 1, big, false);
    feed(input);
    input.clear();
    for i in http::H2_CONTROL_BURST + 1 { http::h2_write_data(input, 1, "", true); }
    feed(input);

    print("DATA for a reset stream past half the connection's window: its WINDOW_UPDATE, and none for the stream:");
    session(http::Config { h2_conn_window: 65535, .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "POST", "/drop-early", "", false);
    http::h2_write_data(input, 1, big, false);
    feed(input);
    print("  window ", conns[h].recv_window, ", credit ", conns[h].taken);
    input.clear();
    for i in 3 { padded(input, 1, 8000); }
    feed(input);
    print("  window ", conns[h].recv_window, ", credit ", conns[h].taken);

    print("a client's GOAWAY, answered with one, then a stream it opens anyway, with DATA, RST_STREAM, and WINDOW_UPDATE: ignored, and the open one answered:");
    let box3 = waits_session(http::Config { mail_slots: 2, max_waiting: 2, .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/wait", "", true);
    http::h2_write_goaway(input, 0, http::H2_NO_ERROR);
    request(input, 3, "POST", "/echo", "", false);
    http::h2_write_data(input, 3, "body", false);
    http::h2_write_window_update(input, 3, 100);
    http::h2_write_rst_stream(input, 3, http::H2_CANCEL);
    feed(input);
    at = stream_at(1);
    streams[at].x.stream.waiting = false;
    feed("", http::WAKE, at);
    http::mail_close(box3);
    http::timer_reset(http::wait_timers, 0);

    for rst in [false, true] {
        print("after a GOAWAY and a stream dropped, ", if rst { "an RST_STREAM" } else { "a PRIORITY of 4 bytes" },
              " for a stream past it, never opened:");
        let box6 = waits_session(http::Config { mail_slots: 2, max_waiting: 2, .. });
        input.clear();
        opening(input, http::H2Settings { .. });
        request(input, 1, "GET", "/wait", "", true);
        http::h2_write_goaway(input, 0, http::H2_NO_ERROR);
        request(input, 3, "GET", "/", "", true);
        if rst { http::h2_write_rst_stream(input, 99, http::H2_CANCEL); }
        else {
            http::h2_head(input, 4, http::H2_PRIORITY, 0, 99);
            for i in 4 { input.push(0); }
        }
        feed(input);
        http::mail_close(box6);
        http::timer_reset(http::wait_timers, 0);
    }

    print("a GOAWAY between a stream's HEADERS and its CONTINUATION, at a handler's end of keep-alive: the stream refused:");
    let box5 = waits_session(http::Config { mail_slots: 2, max_waiting: 2, .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/wait-close", "", true);
    request(input, 3, "GET", "/wait", "", true);
    fb.clear();
    block_of(fb, "GET", "/", "");
    http::h2_head(input, 1, http::H2_HEADERS, http::H2_END_STREAM, 5);
    input.push(fb[0]);
    feed(input);
    at = stream_at(1);
    streams[at].x.stream.waiting = false;
    feed("", http::WAKE, at);
    input.clear();
    http::h2_head(input, fb.len - 1, http::H2_CONTINUATION, http::H2_END_HEADERS, 5);
    input.append(fb[1..]);
    feed(input);
    print("  last stream ", conns[h].last_stream, ", streams ", conns[h].streams.len);
    at = stream_at(3);
    streams[at].x.stream.waiting = false;
    feed("", http::WAKE, at);
    http::mail_close(box5);
    http::timer_reset(http::wait_timers, 0);

    print("this side's GOAWAY at a handler's end of keep-alive, then a stream already sent, with DATA: ignored, and no second GOAWAY:");
    session(http::Config { .. });
    input.clear();
    opening(input, http::H2Settings { .. });
    request(input, 1, "GET", "/close", "", true);
    request(input, 3, "POST", "/echo", "", false);
    http::h2_write_data(input, 3, "body", true);
    feed(input);
    print("  last stream ", conns[h].last_stream, ", streams ", conns[h].streams.len);
}

fn main() {
    trailers();
    closed_in_call();
    basics();
    streamed();
    cut_short();
    translation();
    flow_control();
    waiting();
    answered_early();
    waiting_streams();
    refusals();
    field_limits();
    held_back();
    host_and_length();
    connects();
    self_dependent();
    unknown_length();
    budget_partway();
    short_bodies();
    expectations();
    floods();
    repeats();
    moves();
    late_trailers();
    stalls();
    dropped();
    held_upload();
    late_frames();
}
