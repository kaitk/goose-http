// What answers the client's windows allow, but its blocked socket doesn't take,
// on every loop, over h2c and TLS. Each client opens its windows wide, asks for
// N responses of 1 MiB, and doesn't read its socket. What the handler wrote and
// Config.memory_budget doesn't count stays under LOOSE, about what the kernel
// takes and a pass, and so does the process's memory (Linux). The responses
// begin at HEADERS, at MORE, at the END of a body that came in pieces, at the
// end of one gathered into its REQUEST, and at WAKE, behind another response
// that blocks the socket. A client that reads at last gets each one whole.
// So does one that uploads bodies the handler echoes ECHO times over, reading
// only when it has no window left to send in.
// Pipelined HTTP/1.1 requests are here to compare.
//
// Windows lacks serve_epoll.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;

let MIB: i64 = 1048576;
// Room for all that a case charges, so that nothing is shed.
let SHARE: i64 = 256 * MIB;
let LOOSE: i64 = 24 * MIB;
let WAIT_MS = 30000;
// Streams a case: under Config.h2_max_streams, and their pieces under
// Config.h2_conn_window.
let N = 80;
let PIECE = 12000;

struct St { ends: bool = false, echoes: bool = false }

// The echoed uploads, of UPLOAD bytes each.
let UPLOADS = 4;
let UPLOAD = 1 << 20;
let ECHO = 8;

// The worker's: the bytes its handlers wrote in responses of 1 MiB, the
// REQUESTs of /end and /wait it had, and where the waits are.
var wrote: i64 = 0;
var begun = 0;
var sleepers: http::MailAddress[80] = [http::MailAddress { .. }; 80];
var sleeping = 0;

fn give(out: http::Reply) {
    var body: u8[>..] = [];
    body.resize(MIB, 'b');
    wrote += MIB;
    http::respond(out, 200, "text/plain", body);
}

// "/give" answers at REQUEST, "/more" at MORE, "/end" at END, and "/wait" at
// the WAKE that "/wake" sends to all of them. "/first" is as "/give", with 8
// MiB, which "/stats" doesn't count.
fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if st.echoes && (ev.kind == http::BODY || ev.kind == http::END) {
        if ev.kind == http::END { http::end(out); } else { for i in ECHO { http::send(out, ev.data); } }
        return;
    }
    if ev.kind == http::MORE && st.echoes {
        http::later(out, 120000);
        http::take_input(out);
        return;
    }
    if ev.kind == http::MORE {
        var body: u8[>..] = [];
        body.resize(MIB, 'm');
        wrote += MIB;
        http::send(out, body);
        http::end(out);
        return;
    }
    if ev.kind == http::WAKE || ev.kind == http::END && st.ends { give(out); }
    guard ev.kind == http::REQUEST else { return; }
    let path = ev.req.target;
    if path == "/stats" {
        http::respond(out, 200, "text/plain", str(wrote, " ", http::blocked_held, " ", begun, " ."));
    } else if path == "/wake" {
        for s in sleepers[..sleeping] { http::wake(s, 1); }
        sleeping = 0;
        http::respond(out, 200, "text/plain", "0 0 0 .");
    } else if path == "/more" {
        http::begin(out, 200, -1);
    } else if path == "/echo" {
        st.echoes = true;
        http::begin(out, 200, -1);
    } else if path == "/end" {
        st.ends = true;
        begun++;
    } else if path == "/wait" {
        sleepers[sleeping] = http::later(out, 120000);
        sleeping++;
        begun++;
    } else if path == "/first" {
        var body: u8[>..] = [];
        body.resize(8 * MIB, 'f');
        http::respond(out, 200, "text/plain", body);
    } else { give(out); }
}

thread_fn worker(cfg: http::Config, ctx: tls::Context, kind: i64) {
    var server = http::tls_server(ctx);
    var own = cfg;
    own.emulate_ring = kind == 2;
    let e = if kind == 0 { http::serve_epoll(own, St { .. }, server) { ev, st, out => handle(ev, st, out); } }
            else { http::serve(own, St { .. }, server) { ev, st, out => handle(ev, st, out); } };
    http::exit_on_error(e);
    http::release(server);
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

// A connection: what it read of the server's frames, not yet parsed; the DATA
// bytes and the ends of streams they held; and whether the connection ended.
struct Client {
    s:      http::Socket,
    secure: bool,
    conn:   tls::Conn,
    enc:    http::HpackTable,
    pend:   u8[32768] = [0; 32768],
    plen:   i64       = 0,
    bytes:  i64       = 0,
    whole:  i64       = 0,
    ended:  bool      = false,
    // What the server lets it send, on the connection and on streams 1, 3, ...
    credit:  i64          = http::H2_INITIAL_WINDOW,
    credits: i64[UPLOADS] = [http::H2_INITIAL_WINDOW; UPLOADS],
}

fn handshake(c: Client&) {
    var buf: u8[16384] = [0; 16384];
    loop {
        let r = tls::handshake(c.conn);
        loop {
            let n = tls::drain(c.conn, buf);
            guard n > 0 else { break; }
            assert(http::send_all(c.s, buf[..n], 1000).code == 0);
        }
        guard r == tls::WANT_INPUT else { break; }
        let n = http::recv(c.s, buf, WAIT_MS);
        assert(n > 0);
        tls::feed(c.conn, buf[..n]);
    }
    assert(tls::alpn(c.conn) == "h2");
}

// Sends frames, sealed over TLS.
fn write(c: Client&, frames: const u8[:]) {
    if !c.secure {
        if http::send_all(c.s, frames, 1000).code != 0 { c.ended = true; }
        return;
    }
    assert(tls::write(c.conn, frames) == frames.len);
    var buf: u8[16384] = [0; 16384];
    loop {
        let n = tls::drain(c.conn, buf);
        guard n > 0 else { break; }
        if http::send_all(c.s, buf[..n], 1000).code != 0 {
            c.ended = true;
            return;
        }
    }
}

// The frames whole in what c read.
fn frames(c: Client&) {
    var used = 0;
    loop {
        let f, size, err = http::h2_parse(c.pend[used..c.plen], http::H2_MAX_FRAME_SIZE);
        guard size > 0 else { break; }
        used += size;
        if f.kind == http::H2_DATA {
            c.bytes += f.data.len;
            if f.flags & http::H2_END_STREAM != 0 { c.whole++; }
        }
        if f.kind == http::H2_WINDOW_UPDATE {
            if f.stream == 0 { c.credit += f.increment; }
            else if f.stream / 2 < UPLOADS { c.credits[f.stream / 2] += f.increment; }
        }
    }
    let rest = c.plen - used;
    for i in rest { c.pend[i] = c.pend[used + i]; }
    c.plen = rest;
}

// Reads what the server sent, until the socket has no more.
fn take(c: Client&) {
    var wire: u8[16384] = [0; 16384];
    while !c.ended {
        let room = min(c.pend.len - c.plen, wire.len);
        assert(room > 0);
        if c.secure {
            let k = tls::read(c.conn, c.pend[c.plen..c.plen + room]);
            if k > 0 {
                c.plen += k;
                frames(c);
                continue;
            }
            guard k == tls::WANT_INPUT else {
                c.ended = true;
                return;
            }
        }
        let n = http::recv(c.s, wire[..room]);
        if n == -http::EAGAIN { return; }
        if n == -http::EINTR { continue; }
        if n <= 0 {
            c.ended = true;
            return;
        }
        if c.secure {
            tls::feed(c.conn, wire[..n]);
            continue;
        }
        c.pend[c.plen..c.plen + n].move_from(wire[..n]);
        c.plen += n;
        frames(c);
    }
}

// Reads until n responses came whole, the connection's end, or WAIT_MS.
fn finish(c: Client&, n: i64) {
    let by = http::net_clock_ms() + WAIT_MS;
    while c.whole < n && !c.ended && http::net_clock_ms() < by {
        take(c);
        sleep_ms(1);
    }
}

fn request(out: u8[>..]&, c: Client&, id: i64, method: const u8[:], path: const u8[:]) {
    var fb: u8[>..] = [];
    http::hpack_encode(c.enc, fb, ":method", method);
    http::hpack_encode(c.enc, fb, ":scheme", "http");
    http::hpack_encode(c.enc, fb, ":path", path);
    http::hpack_encode(c.enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, id, fb, method == "GET");
}

// A connection with its windows as wide as they go.
fn connected(port: i32, secure: bool, ctx: tls::Context) -> Client {
    var c = Client { s: dial(if secure { port + 1 } else { port }), secure: secure, conn: tls::Conn { .. },
                     enc: http::hpack_table() };
    if secure {
        c.conn = tls::connect(ctx, "localhost");
        handshake(c);
    }
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { initial_window_size: http::H2_MAX_WINDOW, .. });
    http::h2_write_window_update(out, 0, http::H2_MAX_WINDOW - http::H2_INITIAL_WINDOW);
    write(c, out);
    return c;
}

// N requests for path from stream first on, in one write.
fn ask(c: Client&, method: const u8[:], path: const u8[:], first: i64 = 1) {
    var out: u8[>..] = [];
    for i in N { request(out, c, first + 2 * i, method, path); }
    write(c, out);
}

fn leave(c: Client&) {
    if c.secure { tls::free(c.conn); }
    http::hpack_free(c.enc);
    http::hangup(c.s);
}

// The numbers the worker gives at path, over HTTP/1.1.
fn look(port: i32, path: const u8[:] = "/stats") -> i64[..3] {
    var s = dial(port);
    assert(http::send_all(s, str("GET ", path, " HTTP/1.1\r\nHost: x\r\n\r\n"), 1000).code == 0);
    var got: u8[>..]  = [];
    var buf: u8[4096] = [0; 4096];
    while find(got, " .") < 0 {
        let n = http::recv(s, buf, WAIT_MS);
        assert(n > 0);
        got.append(buf[..n]);
    }
    http::hangup(s);
    var all: i64[..3] = [];
    for w in words(got[find(got, "\r\n\r\n") + 4..]) {
        let n, ok = parse_int(w);
        if ok { all.push(n); }
    }
    assert(all.len == 3);
    return all;
}

// look, once it's the same three times in a row: the worker drives every
// connection that's ready between two of them, so what it still had to write
// for a client would show.
fn settled(port: i32) -> i64[..3] {
    var last = look(port);
    var same = 0;
    while same < 3 {
        sleep_ms(20);
        let now = look(port);
        if now[0] == last[0] && now[1] == last[1] && now[2] == last[2] { same++; } else { same = 0; }
        last = now;
    }
    return last;
}

// Waits until the worker's handlers had n of /end and /wait.
fn began(port: i32, n: i64) {
    let by = http::net_clock_ms() + WAIT_MS;
    while look(port)[2] < n && http::net_clock_ms() < by { sleep_ms(5); }
    assert(look(port)[2] == n);
}

// The process's memory before a loop's cases, and the most charged since: what a
// worker freed may stay with the process, in runs of up to twice their bytes.
var start: i64 = 0;
var most:  i64 = 0;

// What a client that doesn't read made the worker hold, since the handlers had
// written before.
fn held(port: i32, before: i64) -> u8[>..] {
    let now = settled(port);
    let out = now[0] - before;
    most = max(most, now[1]);
    let grown = http::resident() - start;
    let loose = out - now[1];
    if out == 0 { return str("nothing written"); }
    if loose > LOOSE { return str(out / MIB, " MiB written, ", now[1] / MIB, " MiB charged, resident grew by ", grown / MIB, " MiB"); }
    if grown > 2 * most + 2 * LOOSE { return str("resident grew by ", grown / MIB, " MiB, ", most / MIB, " MiB charged at most"); }
    return str("bounded");
}

// Whether UPLOADS bodies sent at once come back whole, ECHO times over.
fn echoed(port: i32, secure: bool, ctx: tls::Context) -> u8[>..] {
    var c = connected(port, secure, ctx);
    var out: u8[>..] = [];
    for k in UPLOADS { request(out, c, 2 * k + 1, "POST", "/echo"); }
    write(c, out);
    var left = [UPLOAD; UPLOADS];
    var piece: u8[>..] = [];
    piece.resize(16384, 'u');
    let by = http::net_clock_ms() + WAIT_MS;
    while c.whole < UPLOADS && !c.ended && http::net_clock_ms() < by {
        var sent = false;
        for k in UPLOADS {
            let n = min(min(piece.len, left[k]), min(c.credit, c.credits[k]));
            guard n > 0 else { continue; }
            out.clear();
            left[k] -= n;
            http::h2_write_data(out, 2 * k + 1, piece[..n], left[k] == 0);
            write(c, out);
            c.credit -= n;
            c.credits[k] -= n;
            sent = true;
        }
        if !sent {
            // The server's socket fills meanwhile.
            sleep_ms(20);
            take(c);
        }
    }
    let all = c.whole == UPLOADS && c.bytes == ECHO * UPLOADS * UPLOAD;
    let says = if all { str("every body whole") } else { str(c.whole, " whole, ", c.bytes, " bytes, ", if c.ended { "ended" } else { "open" }) };
    leave(c);
    return says;
}

fn run(port: i32, secure: bool, ctx: tls::Context) {
    print("  ", if secure { "TLS" } else { "h2c" });
    for how in ["HEADERS", "MORE", "END", "a gathered body", "WAKE"] {
        var c = connected(port, secure, ctx);
        let was = settled(port);
        var want = N;
        if how == "HEADERS" { ask(c, "GET", "/give"); }
        else if how == "MORE" { ask(c, "GET", "/more"); }
        else if how == "WAKE" {
            ask(c, "GET", "/wait");
            began(port, was[2] + N);
            // The socket blocks before the wakes.
            var out: u8[>..] = [];
            request(out, c, 2 * N + 1, "GET", "/first");
            write(c, out);
            want++;
            settled(port);
            look(port, "/wake");
        } else {
            let pieces = how == "END";
            ask(c, "POST", if pieces { "/end" } else { "/give" });
            if pieces {
                // Past what's gathered into one REQUEST.
                var piece: u8[>..] = [];
                piece.resize(PIECE, 'p');
                for i in N {
                    var out: u8[>..] = [];
                    http::h2_write_data(out, 2 * i + 1, piece, false);
                    write(c, out);
                }
                began(port, was[2] + N);
            }
            // So that the ends below come in one read: the worker has had what
            // came before them.
            settled(port);
            var ends: u8[>..] = [];
            for i in N { http::h2_write_data(ends, 2 * i + 1, "x", true); }
            write(c, ends);
        }
        let says = held(port, was[0]);
        finish(c, want);
        let whole = c.whole == want && c.bytes == N * MIB + (if want > N { 8 * MIB } else { 0 });
        print("    at ", how, ": ", says, "; read at last: ", if whole { str("every response whole") }
              else { str(c.whole, " whole, ", c.bytes, " bytes, ", if c.ended { "ended" } else { "open" }) });
        leave(c);
    }
    print("    uploads echoed: ", echoed(port, secure, ctx));
}

// The same responses to pipelined HTTP/1.1 requests.
fn pipelined(port: i32) {
    let was = settled(port);
    var s = dial(port);
    var out: u8[>..] = [];
    for i in N { out.append("GET /give HTTP/1.1\r\nHost: x\r\n\r\n"); }
    assert(http::send_all(s, out, 1000).code == 0);
    print("  HTTP/1.1, pipelined: ", held(port, was[0]));
    http::hangup(s);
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
    let sctx, sok = tls::server(chain, key, ["h2"]);
    let cctx, cok = tls::client_trusting(chain, ["h2"]);
    assert(sok && cok);
    http::budget_share_set(SHARE);
    defer http::budget_share_set(http::BUDGET_UNSET);

    let names = ["serve_epoll", "serve", "serve, emulated"];
    let kinds = check::loops();
    let port = check::ports(2 * kinds.len as i32);
    var ids: i64[>..] = [];
    for kind, k in kinds {
        let own = port + 2 * k as i32;
        // Longer than the test, so that nothing ends a client that doesn't read.
        var cfg = http::Config { address: "127.0.0.1", port: own, workers: 1, idle_ms: 240000, write_ms: 240000,
                                 mail_slots: 256, max_waiting: 256, .. };
        cfg.listeners.push(http::Listener { port: own + 1, tls: true, .. });
        ids.push(thread_spawn(worker, cfg, sctx, kind));
    }
    for kind, k in kinds {
        start = http::resident();
        most = 0;
        let own = port + 2 * k as i32;
        print(names[kind]);
        pipelined(own);
        run(own, false, cctx);
        // The emulation's TLS is the ring's.
        if kind != 2 { run(own, true, cctx); }
    }
    http::stop();
    for id in ids { thread_wait(id); }
    tls::free(sctx);
    tls::free(cctx);
}
