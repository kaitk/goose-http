// What a stuck or leaving client meets, in one table for every protocol and
// loop: CASES lists each combination, with the limit that ends it or why it
// doesn't apply. The outcomes are what the client and the handler see, since
// one protocol resets a stream where another closes the connection. The server
// says which protocol it answered, and CLOSED must come once, with its status,
// neither well before the limit nor well after it. While the clients are stuck
// the worker's budget is charged, and nothing stays charged once they've gone.
// A combination that isn't run prints NOT RUN. Every connection runs at once.
// Windows lacks serve_epoll, TLS and HTTP/3.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import http.hpack;
import http.h2frame;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;
import http.h3;

let H1 = 0;
let H2C = 1;
let H1_TLS = 2;
let H2_TLS = 3;
let H3 = 4;
let PROTOCOLS = 5;
let PROTOCOL_NAMES: const u8[:][PROTOCOLS] = ["HTTP/1.1", "h2c", "HTTP/1.1 over TLS", "h2 over TLS", "HTTP/3"];
let LOOPS = 3;
let LOOP_NAMES: const u8[:][LOOPS] = ["serve_epoll", "serve", "serve, emulated"];

let REQUEST_MS = 1000;
let BODY_MS = 1200;
let WRITE_MS = 1000;
let IDLE_MS = 3500;
let LINGER_MS = 1000;
// How long the handler lets a flood wait.
let FLOOD_MS = 1500;
// HTTP/3's 30 s is a constant: once the clients have stopped, the handler takes
// AGED_MS from its connections' clocks, which leaves this.
let H3_MS = 1500;
let AGED_MS = http::H3_IDLE_MS - H3_MS;
let AGE_AT = 300;
let LEAVE_MS = 500;
// The sweep comes each second, and h2 and HTTP/3 count from the first that
// finds a stream held. The rest is for a busy machine.
let LATE_MS = 2400;
let RUN_MS = 6000;
let TICK_MS = 50;
let PING_MS = 500;
let BIG = 64 << 20;
// What the handler may write behind a shut window: HTTP/3 keeps 128 KiB a
// stream, and the pieces are of 64.
let AHEAD = 512 << 10;
let MAX_BODY = 40000;
let PIECE = 65536;

// How a protocol ends a case: ms after the client's last move, or why it isn't
// run.
struct Way { ms: i64 = 0, not: const u8[:] = "" }
struct Case { name: const u8[:], ways: Way[PROTOCOLS] }

let UNREAD = 0;
let SHUT = 1;
let VANISH = 2;
let UPLOAD = 3;
let TRICKLE = 4;
let NEXT_HEAD = 5;
let IDLE = 6;
let CANCEL = 7;
let LEAVE = 8;
let STAYS = 9;
let TOO_MUCH = 10;
let FLOOD = 11;
let KINDS = 12;
let ONE_WINDOW = "the socket is its only window, as above";
let ONLY_CLOSES = "only a close cancels, as below";
let NO_REFUSAL = "it's closed with no refusal to wait after, as above";
let WINDOWS = "its windows bound what it sends: h2_upload_budget, window_growth";

let CASES: Case[KINDS] = [
    Case { name: "takes nothing of a large response, and sends PINGs where it can",
           ways: [Way { ms: WRITE_MS }, Way { ms: IDLE_MS }, Way { ms: WRITE_MS }, Way { ms: IDLE_MS }, Way { ms: H3_MS }] },
    Case { name: "gives a large response no more window",
           ways: [Way { not: ONE_WINDOW }, Way { ms: WRITE_MS }, Way { not: ONE_WINDOW }, Way { ms: WRITE_MS }, Way { ms: WRITE_MS }] },
    // The kernel says so for a TCP client. A QUIC one just falls silent.
    Case { name: "vanishes in the middle of a response",
           ways: [Way { ms: LEAVE_MS }, Way { ms: LEAVE_MS }, Way { ms: LEAVE_MS }, Way { ms: LEAVE_MS }, Way { ms: H3_MS }] },
    Case { name: "stalls in the middle of a body, and sends PINGs where it can",
           ways: [Way { ms: BODY_MS }, Way { ms: IDLE_MS }, Way { ms: BODY_MS }, Way { ms: IDLE_MS }, Way { ms: H3_MS }] },
    Case { name: "sends its first head a byte at a time",
           ways: [Way { ms: REQUEST_MS }, Way { ms: IDLE_MS }, Way { ms: REQUEST_MS }, Way { ms: IDLE_MS }, Way { ms: H3_MS }] },
    Case { name: "sends its next head so",
           ways: [Way { ms: REQUEST_MS }, Way { ms: IDLE_MS }, Way { ms: REQUEST_MS }, Way { ms: IDLE_MS }, Way { ms: H3_MS }] },
    Case { name: "idles after an answer, and sends PINGs where it can",
           ways: [Way { ms: IDLE_MS }, Way { ms: IDLE_MS }, Way { ms: IDLE_MS }, Way { ms: IDLE_MS }, Way { ms: H3_MS }] },
    Case { name: "cancels its request while the handler waits",
           ways: [Way { not: ONLY_CLOSES }, Way { ms: LEAVE_MS }, Way { not: ONLY_CLOSES }, Way { ms: LEAVE_MS }, Way { ms: LEAVE_MS }] },
    Case { name: "hangs up while the handler waits",
           ways: [Way { ms: LEAVE_MS }, Way { ms: LEAVE_MS }, Way { ms: LEAVE_MS }, Way { ms: LEAVE_MS }, Way { ms: LEAVE_MS }] },
    Case { name: "stalls in a body, and doesn't close after the refusal",
           ways: [Way { ms: BODY_MS + LINGER_MS }, Way { not: NO_REFUSAL }, Way { ms: BODY_MS + LINGER_MS }, Way { not: NO_REFUSAL }, Way { not: NO_REFUSAL }] },
    Case { name: "sends a body past max_body, and doesn't close after the refusal",
           ways: [Way { ms: LINGER_MS }, Way { ms: 0 }, Way { ms: LINGER_MS }, Way { ms: 0 }, Way { ms: 0 }] },
    Case { name: "sends without end while the handler waits, and after the answer",
           ways: [Way { ms: FLOOD_MS }, Way { not: WINDOWS }, Way { ms: FLOOD_MS }, Way { not: WINDOWS }, Way { not: WINDOWS }] },
];

fn secure(p: i64) -> bool { p >= H1_TLS }
fn is_h2(p: i64) -> bool { p == H2C || p == H2_TLS }
fn uploads(kind: i64) -> bool { kind == UPLOAD || kind == STAYS || kind == TOO_MUCH }
fn is_h1(p: i64) -> bool { p == H1 || p == H1_TLS }

// ---- The server ----

struct St { cell: i64 = -1, at: i64 = 0 }

// What the worker saw of each case and protocol, at KINDS * the protocol + the
// case: requests, calls with CLOSED, its status and when it came, the bytes written
// through MORE, and the protocol that Reply names, as one of H1,
// H2C and H3.
struct Seen { requests: i64 = 0, closes: i64 = 0, status: i64 = 0, ms: i64 = 0, wrote: i64 = 0, said: i64 = -1 }
var seen: Seen[KINDS * PROTOCOLS] = [Seen { .. }; KINDS * PROTOCOLS];
// The HTTP/3 connection that "/age" leaves as it is: SHUT's, which write_ms
// is to end.
var shut: i64 = -1;

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST {
        if ev.req.target == "/age" {
            for ci in http::h3conns.len {
                let c .= http::h3conns[ci];
                guard c.live && ci != shut else { continue; }
                c.moved_at -= AGED_MS;
                c.idle_at -= AGED_MS;
                http::h3_touch(ci);
            }
            http::respond(out, 200, "text/plain", " .");
            return;
        }
        if ev.req.target == "/look" {
            var text = str(http::blocked_held, " ", http::h3long_live);
            for s in seen { format(text, " ", s.requests, " ", s.closes, " ", s.status, " ", s.ms, " ", s.wrote, " ", s.said); }
            text.append(" .");
            http::respond(out, 200, "text/plain", text);
            return;
        }
        let cell, ok = parse_int(ev.req.target[1..]);
        assert(ok);
        st.cell = cell;
        st.at = http::net_clock_ms();
        let s .= seen[cell];
        s.requests++;
        s.said = if out.fd < -1 { H3 } else if out.minor == http::H2_MINOR { H2C } else { H1 };
        let kind = cell % KINDS;
        if s.said == H3 && kind == SHUT { shut = -2 - out.fd as i64; }
        if kind <= VANISH { http::begin(out, 200, -1); }
        else if kind == NEXT_HEAD || kind == IDLE { http::respond(out, 200, "text/plain", "ok"); }
        else if kind == CANCEL || kind == LEAVE { http::later(out, 60000); }
        else if kind == FLOOD { http::later(out, FLOOD_MS); }
        return;
    }
    guard st.cell >= 0 else { return; }
    let s .= seen[st.cell];
    if ev.kind == http::MORE {
        var piece: u8[>..] = [];
        piece.resize(PIECE, 'm');
        http::send(out, piece);
        s.wrote += PIECE;
        if s.wrote >= BIG { http::end(out); }
    } else if ev.kind == http::TIMEOUT {
        out.keep_alive = false;
        http::respond(out, 200, "text/plain", "enough");
    } else if ev.kind == http::CLOSED {
        s.closes++;
        s.status = ev.status;
        s.ms = http::net_clock_ms() - st.at;
    }
}

thread_fn worker(cfg: http::Config, ctx: tls::Context, kind: i64) {
    var t = http::tls_server(ctx);
    let fresh = St { .. };
    var q = http::h3_server(fresh);
    var own = cfg;
    own.emulate_ring = kind == 2;
    own.require_ring = kind == 1 && http::ring_probe() >= 0;
    http::exit_on_error(if kind == 0 { http::serve_epoll(own, fresh, t, q) { ev, st, out => handle(ev, st, out); } }
                        else { http::serve(own, fresh, t, q) { ev, st, out => handle(ev, st, out); } });
    http::release(t);
}

// ---- The clients ----

fn dial(port: i32) -> http::Socket {
    for i in 500 {
        let s, e = http::connect("127.0.0.1", port, 1000);
        if e.code == 0 { return s; }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
}

// A connection, HTTP/3's in quics[quic]. What the server said on it: each
// status, a reset, and its end, with when that came. from is when the client
// last moved, and typed how much of a head it has sent.
struct Client {
    kind: i64,
    p:    i64,
    s:    http::Socket = http::Socket { .. },
    conn: tls::Conn    = tls::Conn { .. },
    quic: i64          = -1,
    dec:  http::HpackTable,
    pend: u8[..40000] = [],
    // A flood's bytes for the socket, from at on, and how many went before.
    out:   u8[..20000] = [],
    at:    i64         = 0,
    sent:  i64         = 0,
    said:  u8[..64]    = [],
    typed: i64         = 0,
    ended: bool        = false,
    gone:  bool        = false,
    from:  i64         = 0,
    ms:    i64         = 0,
}

fn pass_on(c: Client&) {
    var buf: u8[16384] = [0; 16384];
    loop {
        let n = tls::drain(c.conn, buf);
        guard n > 0 && http::send_all(c.s, buf[..n], 1000).code == 0 else { return; }
    }
}

fn write(c: Client&, bytes: const u8[:]) {
    guard !c.ended && !c.gone else { return; }
    if !secure(c.p) {
        http::send_all(c.s, bytes, 1000);
        return;
    }
    assert(tls::write(c.conn, bytes) == bytes.len);
    pass_on(c);
}

// The connection has ended, and the client closes its side.
fn over(c: Client&) {
    c.ended = true;
    c.ms = http::net_clock_ms() - c.from;
    if c.p != H3 && c.kind != STAYS && c.kind != TOO_MUCH { http::hangup(c.s); }
}

// What the bytes in c.pend say.
fn parse(c: Client&) {
    if is_h1(c.p) {
        if starts_with(c.pend, "HTTP/1.1 ") && c.pend.len >= 12 { format(c.said, c.pend[9..12], ", "); }
        c.pend.clear();
        return;
    }
    var used = 0;
    loop {
        let f, size, err = http::h2_parse(c.pend[used..], http::H2_MAX_FRAME_SIZE);
        guard size > 0 else { break; }
        used += size;
        if f.kind == http::H2_RST_STREAM { format(c.said, if f.error == http::H2_CANCEL { "reset, " } else if f.error == http::H2_NO_ERROR { "stopped, " } else { "reset otherwise, " }); }
        if f.kind == http::H2_HEADERS {
            var scratch: u8[>..] = [];
            http::hpack_decode(c.dec, f.data, scratch) { n, v => if n == ":status" { format(c.said, v, ", "); } };
        }
    }
    let rest = c.pend.len - used;
    for i in rest { c.pend[i] = c.pend[used + i]; }
    c.pend.resize(rest, 0);
}

// Reads what the server sent.
fn take(c: Client&, quics: h3client::Client[>..]&) {
    guard !c.ended && !c.gone else { return; }
    if c.p == H3 {
        let q .= quics[c.quic];
        h3client::take(q, 0);
        if q.closed { over(c); }
        return;
    }
    var buf: u8[16384] = [0; 16384];
    loop {
        let n = http::recv(c.s, buf);
        if n == -http::EAGAIN { return; }
        if n == -http::EINTR { continue; }
        guard n > 0 else { break; }
        if secure(c.p) {
            tls::feed(c.conn, buf[..n]);
            loop {
                let k = tls::read(c.conn, buf);
                guard k > 0 else { break; }
                c.pend.append(buf[..k]);
                parse(c);
            }
        } else {
            c.pend.append(buf[..n]);
            parse(c);
        }
        // It leaves before it has read it all.
        if c.kind == VANISH { return; }
    }
    over(c);
}

fn h2_request(out: u8[>..]&, kind: i64, path: const u8[:]) {
    var enc = http::hpack_table();
    defer http::hpack_free(enc);
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", if uploads(kind) { "POST" } else { "GET" });
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", path);
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, 1, fb, !uploads(kind));
}

// Connects, and sends what comes before the client gets stuck. The part of a
// body is more than is gathered before REQUEST.
fn open(kind: i64, p: i64, port: i32, ctx: tls::Context, sctx: tls::Context, quics: h3client::Client[>..]&) -> Client {
    var c = Client { kind: kind, p: p, dec: http::hpack_table(), .. };
    let path = str("/", KINDS * p + kind);
    var out: u8[>..] = [];
    if p == H3 {
        c.quic = quics.len;
        quics.push(h3client::connected(sctx, port, h3client::Hello { window: if kind == SHUT { 65536 } else { 1 << 24 }, .. }));
        let q .= quics[c.quic];
        q.skim = kind <= VANISH;
        c.from = http::net_clock_ms();
        if kind == TRICKLE || kind == NEXT_HEAD {
            if kind == NEXT_HEAD { h3client::request(q, 0, "GET", path); }
            // A HEADERS frame of 1,000 bytes, which trickle in.
            h3client::send_stream(q, if kind == TRICKLE { 0 } else { 4 }, "\x01\x43\xe8\x00\x00", false);
            return c;
        }
        h3client::request(q, 0, if uploads(kind) { "POST" } else { "GET" }, path, !uploads(kind));
        if uploads(kind) { h3client::body(q, 0, 'u', if kind == TOO_MUCH { 50000 } else { 20000 }, false); }
        q.silent = kind == UNREAD;
        q.mute = kind == VANISH;
        return c;
    }
    c.s = dial(if secure(p) { port } else if p == H1 { port + 1 } else { port + 2 });
    if secure(p) {
        c.conn = tls::connect(ctx, "localhost");
        var buf: u8[16384] = [0; 16384];
        loop {
            let r = tls::handshake(c.conn);
            pass_on(c);
            guard r == tls::WANT_INPUT else { break; }
            let n = http::recv(c.s, buf, 5000);
            assert(n > 0);
            tls::feed(c.conn, buf[..n]);
        }
        assert(tls::alpn(c.conn) == (if is_h2(p) { "h2" } else { "http/1.1" }));
    }
    var body: u8[>..] = [];
    body.resize(20000, 'u');
    let upload = uploads(kind);
    if is_h2(p) {
        out.append(http::H2_PREFACE);
        http::h2_write_settings(out, http::H2Settings { initial_window_size: if kind == SHUT { 1000 } else { http::H2_MAX_WINDOW }, .. });
        http::h2_write_window_update(out, 0, http::H2_MAX_WINDOW - http::H2_INITIAL_WINDOW);
        if kind != TRICKLE { h2_request(out, kind, path); }
        for i in if kind == TOO_MUCH { 5 } else if upload { 2 } else { 0 } { http::h2_write_data(out, 1, body[..10000], false); }
        // A HEADERS frame of 200 bytes, which trickle in.
        if kind == TRICKLE || kind == NEXT_HEAD { http::h2_head(out, 200, http::H2_HEADERS, http::H2_END_HEADERS, if kind == TRICKLE { 1 } else { 3 }); }
    } else if kind == TOO_MUCH {
        format(out, "POST ", path, " HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nc350\r\n", body);
    } else if upload {
        format(out, "POST ", path, " HTTP/1.1\r\nHost: x\r\nContent-Length: 30000\r\n\r\n", body);
    } else if kind != TRICKLE {
        format(out, "GET ", path, " HTTP/1.1\r\nHost: x\r\n\r\n");
    } else {
        // The head's first byte: a connection that has sent nothing is closed with
        // no 408, which it was when opening the other clients took request_ms.
        out.push('G');
        c.typed = 1;
    }
    c.from = http::net_clock_ms();
    write(c, out);
    return c;
}

// Sends what the socket takes, up to BIG. It doesn't read, so only a reset
// ends it.
fn flood(c: Client&) {
    let piece = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx";
    while c.sent < BIG {
        if c.at == c.out.len {
            c.sent += c.out.len;
            c.at = 0;
            c.out.clear();
            var plain: u8[>..] = [];
            for i in 256 { plain.append(piece); }
            if secure(c.p) {
                assert(tls::write(c.conn, plain) == plain.len);
                var buf: u8[20000] = [0; 20000];
                loop {
                    let n = tls::drain(c.conn, buf);
                    guard n > 0 else { break; }
                    c.out.append(buf[..n]);
                }
            } else { c.out.append(plain); }
        }
        let n = http::send(c.s, c.out[c.at..]);
        if n == -http::EAGAIN || n == -http::EINTR { return; }
        guard n > 0 else {
            over(c);
            return;
        }
        c.at += n;
    }
}

// What c does while it's stuck, elapsed ms after it began: now and then where
// ping says so.
fn tick(c: Client&, elapsed: i64, ping: bool, quics: h3client::Client[>..]&) {
    guard !c.ended && !c.gone else { return; }
    // In the middle of a response, once its status came too.
    let leaves = elapsed >= LEAVE_MS && (c.kind == CANCEL || c.kind == LEAVE || c.kind == VANISH && c.p != H3 && c.said.len > 0);
    var out: u8[>..] = [];
    if c.p == H3 {
        let q .= quics[c.quic];
        if leaves {
            c.gone = true;
            if c.kind == CANCEL { h3client::cancel(q, 0); } else { h3client::leave(q); }
        } else if c.kind == TRICKLE || c.kind == NEXT_HEAD {
            h3client::send_stream(q, if c.kind == TRICKLE { 0 } else { 4 }, "\x00", false);
        } else if ping && c.kind != VANISH { h3client::send_ping(q); }
        return;
    }
    if c.kind == FLOOD {
        flood(c);
        return;
    }
    if leaves {
        c.gone = true;
        if c.kind != CANCEL { http::hangup(c.s); }
        else {
            http::h2_write_rst_stream(out, 1, http::H2_CANCEL);
            c.gone = false;
            c.kind = LEAVE + 1;
        }
    }
    if c.kind == TRICKLE || c.kind == NEXT_HEAD {
        let head = "GET /";
        out.push(if is_h2(c.p) { 0x82 } else if c.typed < head.len { head[c.typed] } else { 'x' });
        c.typed++;
    }
    else if ping && is_h2(c.p) { http::h2_write_ping(out, "12345678", false); }
    if out.len > 0 { write(c, out); }
}

// The numbers a loop answers path with over HTTP/1.1.
fn ask(port: i32, path: const u8[:]) -> i64[>..] {
    var s = dial(port + 1);
    assert(http::send_all(s, str("GET ", path, " HTTP/1.1\r\nHost: x\r\n\r\n"), 1000).code == 0);
    var got: u8[>..]  = [];
    var buf: u8[4096] = [0; 4096];
    while find(got, " .") < 0 {
        let n = http::recv(s, buf, 5000);
        assert(n > 0);
        got.append(buf[..n]);
    }
    http::hangup(s);
    var all: i64[>..] = [];
    for w in words(got[find(got, "\r\n\r\n") + 4..]) {
        let n, ok = parse_int(w);
        if ok { all.push(n); }
    }
    return all;
}

// What came of case kind over protocol p, from the client and from the loop's
// answer to "/look".
fn outcome(c: const Client&, kind: i64, look: const i64[:], quics: h3client::Client[>..]&) -> u8[>..] {
    let s = look[2 + 6 * (KINDS * c.p + kind)..][..6];
    var line = str(c.said);
    if c.p == H3 {
        let g .= h3client::stream(quics[c.quic], 0);
        if g.len > 0 {
            let text = if kind <= VANISH { str("200") } else { h3client::answer(quics[c.quic], 0) };
            format(line, text[..3], ", ");
        }
        if g.reset == http::H3_REQUEST_CANCELLED { line.append("reset, "); }
        if quics[c.quic].closed && quics[c.quic].code != http::H3_NO_ERROR { format(line, "code ", quics[c.quic].code, ", "); }
    }
    line.append(if kind == CANCEL || kind == LEAVE || kind == VANISH { "left" } else if c.ended { "closed" } else { "open" });
    if s[4] >= BIG { line.append(", all of it written"); }
    else if (kind == SHUT || c.p == H3) && s[4] > AHEAD { format(line, ", ", s[4], " bytes written ahead"); }
    if c.sent >= BIG { line.append(", all of it taken"); }
    if s[1] == 0 { line.append(", no CLOSED"); }
    else {
        format(line, ", CLOSED ", s[2]);
        if s[1] > 1 { format(line, " ", s[1], " times"); }
    }
    let want = CASES[kind].ways[c.p].ms;
    let ms = if s[1] > 0 { s[3] } else { c.ms };
    if s[1] == 0 && !c.ended { return line; }
    if ms < want - 200 { format(line, ", early at ", ms, " ms"); }
    if ms > want + LATE_MS { format(line, ", late at ", ms, " ms"); }
    let said = if is_h1(c.p) { H1 } else if is_h2(c.p) { H2C } else { H3 };
    if s[0] != (if kind == TRICKLE { 0 } else { 1 }) || kind != TRICKLE && s[5] != said { format(line, ", ", s[0], " requests of protocol ", s[5]); }
    return line;
}

fn main() {
    var chain: u8[>..] = [];
    var key:   u8[>..] = [];
    let failed = tls::run() {
        let k = tls::key_generate(tls::P256);
        chain = tls::self_signed(k, ["localhost"], 1);
        key = tls::key_pem(k);
        tls::free(k);
    };
    assert(failed.len == 0);
    let sctx, sok = tls::server(chain, key, ["h3", "h2", "http/1.1"]);
    let h1ctx, ok1 = tls::client_trusting(chain, ["http/1.1"]);
    let h2ctx, ok2 = tls::client_trusting(chain, ["h2"]);
    assert(sok && ok1 && ok2);
    // More than all of them hold: nothing goes for it.
    http::budget_share_set(1 << 30);
    defer http::budget_share_set(http::BUDGET_UNSET);

    let port = check::ports(3 * LOOPS as i32);
    var ids: i64[>..] = [];
    for loop_kind in LOOPS {
        let own = port + 3 * loop_kind as i32;
        var cfg = http::Config { address: "127.0.0.1", port: own, tls: true, h3: true, workers: 1, max_body: MAX_BODY, request_ms: REQUEST_MS,
                                 body_ms: BODY_MS, write_ms: WRITE_MS, idle_ms: IDLE_MS, linger_ms: LINGER_MS, grace_ms: 1000, mail_slots: 64, max_waiting: 64, .. };
        cfg.listeners.push(http::Listener { port: own + 1, .. });
        cfg.listeners.push(http::Listener { port: own + 2, h2c: true, .. });
        ids.push(thread_spawn(worker, cfg, sctx, loop_kind));
    }

    // HTTP/3's pool of long runs begins with a few bytes in use.
    var before: i64[>..] = [];
    for l in LOOPS { before.append(ask(port + 3 * l as i32, "/look")[..2]); }
    // at says which client runs a combination.
    var quics:   h3client::Client[>..]          = [];
    var clients: Client[>..]                    = [];
    var at:      i64[LOOPS * PROTOCOLS * KINDS] = [-1; LOOPS * PROTOCOLS * KINDS];
    for l in LOOPS { for p in PROTOCOLS { for kind in KINDS {
        guard CASES[kind].ways[p].not.len == 0 else { continue; }
        at[(l * PROTOCOLS + p) * KINDS + kind] = clients.len;
        clients.push(open(kind, p, port + 3 * l as i32, if is_h2(p) { h2ctx } else { h1ctx }, sctx, quics));
    } } }
    let start = http::net_clock_ms();
    var aged = false;
    var pinged: i64      = 0;
    var during: i64[>..] = [];
    loop {
        let elapsed = http::net_clock_ms() - start;
        guard elapsed < RUN_MS else { break; }
        if !aged && elapsed >= AGE_AT {
            aged = true;
            for l in LOOPS {
                during.append(ask(port + 3 * l as i32, "/look")[..2]);
                ask(port + 3 * l as i32, "/age");
            }
        }
        let ping = elapsed - pinged >= PING_MS;
        if ping { pinged = elapsed; }
        for &c in clients {
            if c.kind != UNREAD && c.kind != FLOOD || c.p == H3 { take(c, quics); }
            tick(c, http::net_clock_ms() - c.from, ping, quics);
        }
        sleep_ms(TICK_MS);
    }

    var looks: i64[>..] = [];
    for l in LOOPS { looks.append(ask(port + 3 * l as i32, "/look")); }
    let each = looks.len / LOOPS;
    // Those that took nothing read what's left, up to its end.
    for &c in clients {
        for i in 1000 {
            take(c, quics);
            guard c.kind == UNREAD && !c.ended else { break; }
            sleep_ms(1);
        }
    }
    for kind in KINDS {
        print("A client that ", CASES[kind].name);
        for p in PROTOCOLS {
            let way = CASES[kind].ways[p];
            if way.not.len > 0 {
                print("  ", PROTOCOL_NAMES[p], ": not run, ", way.not);
                continue;
            }
            var first: u8[>..] = [];
            for l in LOOPS {
                let k = at[(l * PROTOCOLS + p) * KINDS + kind];
                let line = if k < 0 { str("NOT RUN") } else { outcome(clients[k], kind, looks[each * l..], quics) };
                if l == 0 {
                    first.append(line);
                    print("  ", PROTOCOL_NAMES[p], ": ", line);
                } else if line != first { print("    but ", LOOP_NAMES[l], ": ", line); }
            }
        }
    }

    for &c in clients {
        if c.p == H3 {
            if !c.ended && c.kind != LEAVE { h3client::leave(quics[c.quic]); }
            h3client::close(quics[c.quic]);
        } else {
            if secure(c.p) { tls::free(c.conn); }
            http::hangup(c.s);
        }
        http::hpack_free(c.dec);
    }
    print("Charged to the budget, by TCP's and HTTP/3's connections");
    for l in LOOPS {
        var left: i64[2] = [0; 2];
        for i in 100 {
            let now = ask(port + 3 * l as i32, "/look");
            for j in 2 { left[j] = now[j] - before[2 * l + j]; }
            if left[0] == 0 && left[1] == 0 { break; }
            sleep_ms(20);
        }
        print("  ", LOOP_NAMES[l], ": while they're stuck ", during[2 * l] > before[2 * l], " ", during[2 * l + 1] > before[2 * l + 1],
              ", after ", left[0], " and ", left[1], " bytes");
    }
    http::stop();
    for id in ids { thread_wait(id); }
    tls::free(sctx);
    tls::free(h1ctx);
    tls::free(h2ctx);
}
