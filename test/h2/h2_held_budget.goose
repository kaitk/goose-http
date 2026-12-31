// What h2 responses hold for their client's windows, under
// Config.memory_budget, on every loop, over h2c and TLS, with a worker's share
// of 12 MiB:
//
// - They're charged in bytes. A client that opens its window a byte at a time
//   keeps its response while there's room, and the charge returns with it.
// - Past the share, the connection charged longest is reset, its handler given
//   CLOSED once, and a younger one gets its responses whole after.
// - One that asks for more than the share alone is reset, and no other, and so
//   is one whose blocked socket's 3 MiB takes it past the share.
// - A socket that has drained counts no more for what comes next.
// - A connection reset while its handler waits, with a WAKE on its way, gets
//   CLOSED once and no WAKE.
// - The connection being answered is reset where MORE, END, or a BODY held
//   through a wait writes more than there's room for. The first's handler gets
//   CLOSED, and the others', which have answered, nothing more.
// - Connections that each ask for 128 MiB are reset, the memory they made the
//   worker hold stays bounded, and another client gets its responses whole.
// - Once they're gone, one connection may have the whole share again.
//
// Windows lacks serve_epoll.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;

let MIB:   i64 = 1048576;
let SHARE: i64 = 12 * MIB;
let WAIT_MS = 5000;
let WIDE = 1 << 24;

// When a request is answered, but for one at REQUEST.
let AT_MORE = 1;
let AT_END = 2;
let AT_BODY = 3;
struct St { at: i64 = 0 }

// The worker's: how many calls with CLOSED and with WAKE its handlers got, and
// where the last "/wait" waits.
var closes = 0;
var wakes = 0;
var sleeper = http::MailAddress { .. };

// "/open" begins a response, sends 1 MiB of it, and leaves it open, and
// "/wait" waits after that. "/wake" wakes the last of those, and then answers
// with 8 MiB. "/more", "/end" and "/late" write 2 MiB at MORE, at END, and at
// the BODY that comes after a wait. Another path is the length of its answer.
fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::CLOSED { closes++; }
    if ev.kind == http::WAKE { wakes++; }
    var body: u8[>..] = [];
    if ev.kind != http::REQUEST {
        body.resize(2 * MIB, 'l');
        if ev.kind == http::MORE && st.at == AT_MORE { http::send(out, body); }
        else if ev.kind == http::END && st.at == AT_END || ev.kind == http::BODY && st.at == AT_BODY {
            http::respond(out, 200, "text/plain", body);
        }
        return;
    }
    let path = ev.req.target;
    if path == "/held" {
        http::respond(out, 200, "text/plain", str(http::blocked_held, " held, ", closes, " closed"));
    } else if path == "/wakes" {
        http::respond(out, 200, "text/plain", str(wakes, " woken, ", closes, " closed"));
    } else if path == "/open" || path == "/wait" {
        body.resize(MIB, 'o');
        http::begin(out, 200, -1);
        http::send(out, body);
        if path == "/wait" { sleeper = http::later(out, 60000); }
    } else if path == "/more" {
        st.at = AT_MORE;
        http::begin(out, 200, -1);
    } else if path == "/end" {
        st.at = AT_END;
    } else if path == "/late" {
        st.at = AT_BODY;
        http::later(out, 200);
    } else {
        if path == "/wake" { http::wake(sleeper, 1); }
        let n, ok = parse_int(path[1..]);
        body.resize(if ok { n } else { 8 * MIB }, 'b');
        http::respond(out, 200, "text/plain", body);
    }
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
// bytes, the ends of streams, and the PINGs' answers they held; and whether the
// connection ended.
struct Client {
    s:      http::Socket,
    secure: bool,
    conn:   tls::Conn,
    enc:    http::HpackTable,
    pend:   u8[32768] = [0; 32768],
    plen:   i64       = 0,
    bytes:  i64       = 0,
    whole:  i64       = 0,
    pongs:  i64       = 0,
    ended:  bool      = false,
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
        if f.kind == http::H2_PING { c.pongs++; }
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

// Reads until DONE, the connection's end, or WAIT_MS.
fn until<DONE>(c: Client&) {
    let by = http::net_clock_ms() + WAIT_MS;
    loop {
        take(c);
        guard !DONE() && !c.ended && http::net_clock_ms() < by else { return; }
        sleep_ms(2);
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

// Opens the windows of c's streams, those to come too, and the connection's.
fn widen(c: Client&) {
    var out: u8[>..] = [];
    http::h2_write_settings(out, http::H2Settings { initial_window_size: WIDE, .. });
    http::h2_write_window_update(out, 0, WIDE);
    write(c, out);
}

// A connection whose windows are 0, that asks for first, and then path n
// times. The first is a GET, or a POST with its body still to come.
fn ask(port: i32, secure: bool, ctx: tls::Context, first: const u8[:], n: i64 = 0, path: const u8[:] = "",
       method: const u8[:] = "GET") -> Client {
    var c = Client { s: dial(if secure { port + 1 } else { port }), secure: secure, conn: tls::Conn { .. },
                     enc: http::hpack_table() };
    if secure {
        c.conn = tls::connect(ctx, "localhost");
        handshake(c);
    }
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { initial_window_size: 0, .. });
    request(out, c, 1, method, first);
    for i in n { request(out, c, 2 * i + 3, "GET", path); }
    write(c, out);
    return c;
}

fn leave(c: Client&) {
    if c.secure { tls::free(c.conn); }
    http::hpack_free(c.enc);
    http::hangup(c.s);
}

// Whether c's connection still answers a PING. macOS can drop the reset of one
// whose client's receive buffer is full, and sends another for the PING.
fn state(c: Client&) -> const u8[:] {
    let before = c.pongs;
    if !c.ended {
        var out: u8[>..] = [];
        http::h2_write_ping(out, "a PING..", false);
        write(c, out);
    }
    until(c) { c.pongs > before };
    if !c.ended && c.pongs == before { return "silent"; }
    return if c.ended { "reset" } else { "kept" };
}

// What the worker says at path, over HTTP/1.1.
fn look(port: i32, path: const u8[:] = "/held") -> u8[>..] {
    var s = dial(port);
    assert(http::send_all(s, str("GET ", path, " HTTP/1.1\r\nHost: x\r\n\r\n"), 1000).code == 0);
    var got: u8[>..]  = [];
    var buf: u8[4096] = [0; 4096];
    while find(got, " closed") < 0 {
        let n = http::recv(s, buf, WAIT_MS);
        assert(n > 0);
        got.append(buf[..n]);
    }
    http::hangup(s);
    return str(got[find(got, "\r\n\r\n") + 4..]);
}

// look, once held bytes are, or what it is after WAIT_MS.
fn settled(port: i32, held: i64) -> u8[>..] {
    let want = str(held, " held");
    let by = http::net_clock_ms() + WAIT_MS;
    loop {
        let now = look(port);
        if starts_with(now, want) || http::net_clock_ms() >= by { return now; }
        sleep_ms(5);
    }
}

// Whether a client that reads gets a small response and a large one.
fn served(port: i32, secure: bool, ctx: tls::Context) -> const u8[:] {
    var c = ask(port, secure, ctx, "/100", 1, str("/", 4 * MIB));
    widen(c);
    until(c) { c.whole == 2 };
    let all = c.whole == 2 && c.bytes == 100 + 4 * MIB;
    leave(c);
    return if all { "both responses whole" } else { "less" };
}

// The resets that a blocked socket, a handler that waits, and handlers called
// after REQUEST take part in.
fn beside(port: i32, secure: bool, ctx: tls::Context) {
    let mib = str("/", MIB);
    var small = ask(port, secure, ctx, mib);
    settled(port, MIB);
    var stuck = ask(port, secure, ctx, str("/", 10 * MIB));
    settled(port, 11 * MIB);
    widen(stuck);
    let after = settled(port, MIB);
    print("    10 MiB held, then its socket blocks: ", state(stuck), ", the other ", state(small), ", ", after);
    leave(stuck);
    leave(small);

    var drains = ask(port, secure, ctx, str("/", 8 * MIB));
    settled(port, 8 * MIB);
    widen(drains);
    settled(port, 8 * MIB + http::BLOCKED_RESERVE);
    // Read while the first still goes out.
    var out: u8[>..] = [];
    http::h2_write_window_update(out, 0, WIDE);
    request(out, drains, 3, "GET", str("/", 10 * MIB));
    write(drains, out);
    until(drains) { drains.whole == 2 };
    print("    its socket drains, and it asks for 10 MiB: ", drains.whole, " whole, ", settled(port, 0), ", ", state(drains));
    out.clear();
    http::h2_write_settings(out, http::H2Settings { initial_window_size: 0, .. });
    request(out, drains, 5, "GET", str("/", 10 * MIB));
    write(drains, out);
    print("    and then with its window shut: ", settled(port, 10 * MIB), ", ", state(drains));
    leave(drains);
    settled(port, 0);

    var waits = ask(port, secure, ctx, "/wait", 4, mib);
    settled(port, 5 * MIB);
    var wakes = ask(port, secure, ctx, "/wake");
    until(waits) { false };
    settled(port, 8 * MIB);
    print("    one that waits, as it's woken: ", state(waits), ", ", look(port, "/wakes"));
    leave(waits);
    leave(wakes);
    settled(port, 0);

    for path in ["/more", "/end", "/late"] {
        var c = ask(port, secure, ctx, path, 11, mib, if path == "/more" { "GET" } else { "POST" });
        settled(port, 11 * MIB);
        var last: u8[>..] = [];
        if path == "/more" { http::h2_write_window_update(last, 1, 1); }
        else {
            // Past what's gathered into one REQUEST.
            var piece: u8[>..] = [];
            piece.resize(12000, 'p');
            http::h2_write_data(last, 1, piece, false);
            http::h2_write_data(last, 1, "last", true);
        }
        write(c, last);
        until(c) { false };
        print("    ", path, " past the share: ", state(c), ", ", settled(port, 0));
        leave(c);
    }
}

fn run(port: i32, secure: bool, ctx: tls::Context) {
    print("  ", if secure { "TLS" } else { "h2c" });
    let mib = str("/", MIB);

    var slow = ask(port, secure, ctx, "/262144");
    settled(port, 262144);
    for i in 5 {
        var out: u8[>..] = [];
        http::h2_write_window_update(out, 1, 1);
        write(slow, out);
        until(slow) { slow.bytes == i + 1 };
    }
    print("    a byte at a time: ", slow.bytes, " bytes, ", settled(port, 262144), ", ", state(slow));
    widen(slow);
    until(slow) { slow.whole == 1 };
    print("    its window opened: ", slow.bytes, " bytes, ", settled(port, 0));
    leave(slow);

    var a = ask(port, secure, ctx, "/open", 4, mib);
    settled(port, 5 * MIB);
    var b = ask(port, secure, ctx, mib, 4, mib);
    print("    two hold: ", settled(port, 10 * MIB));
    var c = ask(port, secure, ctx, mib, 4, mib);
    until(a) { false };
    print("    a third asks: the first is ", state(a), ", the second ", state(b), ", the third ", state(c), ", ",
          settled(port, 10 * MIB));
    leave(a);
    leave(c);
    print("    the third leaves: ", settled(port, 5 * MIB));
    widen(b);
    until(b) { b.whole == 5 };
    print("    the second opens its window: ", b.bytes, " bytes, ", settled(port, 0));
    leave(b);

    var small = ask(port, secure, ctx, mib);
    settled(port, MIB);
    var huge = ask(port, secure, ctx, str("/", SHARE + 1));
    until(huge) { false };
    print("    one response past the share: ", state(huge), ", the other ", state(small), ", ", settled(port, MIB));
    leave(huge);
    print("    beside it, a client that reads gets ", served(port, secure, ctx));

    let before = http::resident();
    var floods: Client[>..] = [];
    for i in 4 {
        floods.push(ask(port, secure, ctx, "/open", 127, mib));
        until(floods[i]) { false };
    }
    var ended = 0;
    for &f in floods { if f.ended { ended++; } }
    print("    four that ask for 128 MiB each: ", ended, " reset, the oldest ", state(small), ", ", settled(port, 0));
    print("    resident memory grew by less than 64 MiB: ", http::resident() - before < 64 * MIB);
    for &f in floods { leave(f); }
    leave(small);
    print("    after them, a client that reads gets ", served(port, secure, ctx));

    var full = ask(port, secure, ctx, mib, SHARE / MIB - 1, mib);
    print("    the whole share for one: ", settled(port, SHARE), ", ", state(full));
    leave(full);
    print("    it leaves: ", settled(port, 0));
    beside(port, secure, ctx);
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
        // Longer than the test, so that the budget alone ends a connection.
        var cfg = http::Config { address: "127.0.0.1", port: own, workers: 1, idle_ms: 120000, write_ms: 120000,
                                 mail_slots: 64, max_waiting: 64, .. };
        cfg.listeners.push(http::Listener { port: own + 1, tls: true, .. });
        ids.push(thread_spawn(worker, cfg, sctx, kind));
    }
    for kind, k in kinds {
        print(names[kind]);
        run(port + 2 * k as i32, false, cctx);
        // The emulation's TLS is the ring's.
        if kind != 2 { run(port + 2 * k as i32, true, cctx); }
    }
    http::stop();
    for id in ids { thread_wait(id); }
    tls::free(sctx);
    tls::free(cctx);
}
