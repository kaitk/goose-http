// An h2 stream that flow control holds for write_ms is reset with CANCEL, on
// both loops, over h2c and TLS, while idle_ms keeps its connection: a response
// begun beside an upload that keeps coming, whose handler gets CLOSED while
// the upload is answered, and responses written whole that their stream's
// window or the connection's holds, reset with no call. A response whose
// window opens a byte every 500 ms, with DATA waiting or through MORE, and one
// that waits with nothing unsent, aren't reset; nor are two responses that
// share a connection window the client opens 16 KiB at a time, which both
// move. Every connection runs at once.
// Windows lacks serve_epoll.
import std;
import http from "../../";
import http.hpack;
import http.h2frame;
import tls from "github.com/kaitk/goose-tls@v0.0.10";
import http.tls;

let WRITE_MS = 1000;
// The upload beside BESIDE's response ends after the sweeps that reset that
// response, with time to spare, and the run after its answer.
let UPLOAD_MS = 5000;
let RUN_MS = 7000;
let TICK_MS = 100;
let TRICKLE_MS = 500;
let WHOLE_BYTES = 100000;
// SHARED's two responses, each more than the connection's window lets go
// in RUN_MS, and how often the client opens that window by 16 KiB.
let SHARED_BYTES = 400000;
let SHARED_MS = 200;

let BESIDE = 0;
let WHOLE = 1;
let CONN = 2;
let TRICKLE = 3;
let TRICKLE_MORE = 4;
let WAITING = 5;
let SHARED = 6;
let KINDS = 7;
// The upload beside BESIDE's response.
let COUNT = 7;
let NAMES = [
    "a response begun, beside an upload that keeps coming",
    "a response written whole, held by its stream's window",
    "a response written whole, held by the connection's window",
    "a response written whole, its window opened a byte every 500 ms",
    "a response through MORE, its window opened a byte every 500 ms",
    "a response begun, waiting with nothing unsent",
    "two responses written whole, the connection's window opened 16 KiB every 200 ms",
];

struct St { kind: i64 = -1, at: i64 = 0 }

// The worker's: which stream 1s got CLOSED, 'c', at 4 * kind + the variant,
// serve_epoll h2c, TLS, then serve h2c, TLS.
var closed: u8[4 * KINDS] = ['-'; 4 * KINDS];

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST && ev.req.target == "/closed" {
        http::respond(out, 200, "text/plain", closed);
        return;
    }
    if ev.kind == http::REQUEST {
        if ev.req.target == "/count" { st.kind = COUNT; }
        else {
            let at, ok = parse_int(ev.req.target[1..]);
            assert(ok);
            st.at = at;
            st.kind = at / 4;
        }
    }
    let kind = st.kind;
    if kind == COUNT {
        if ev.whole || ev.kind == http::END { http::respond(out, 200, "text/plain", "counted"); }
        return;
    }
    if ev.kind == http::CLOSED {
        if kind >= 0 { closed[st.at] = 'c'; }
        return;
    }
    if ev.kind == http::MORE {
        if kind == TRICKLE_MORE { http::send(out, "m"); }
        return;
    }
    guard ev.kind == http::REQUEST else { return; }
    if kind == BESIDE {
        var body: u8[>..] = [];
        body.resize(1000, 'b');
        http::begin(out, 200, -1);
        http::send(out, body);
    } else if kind == WHOLE || kind == CONN || kind == TRICKLE || kind == SHARED {
        var body: u8[>..] = [];
        body.resize(if kind == SHARED { SHARED_BYTES } else { WHOLE_BYTES }, 'w');
        http::respond(out, 200, "text/plain", body);
    } else if kind == TRICKLE_MORE {
        http::begin(out, 200, -1);
    } else if kind == WAITING {
        http::begin(out, 200, -1);
        http::later(out, 60000);
    }
}

thread_fn on_ring(cfg: http::Config, ctx: tls::Context) {
    var server = http::tls_server(ctx);
    http::exit_on_error(http::serve(cfg, St { .. }, server) { ev, st, out => handle(ev, st, out); });
    http::release(server);
}

thread_fn on_epoll(cfg: http::Config, ctx: tls::Context) {
    var server = http::tls_server(ctx);
    http::exit_on_error(http::serve_epoll(cfg, St { .. }, server) { ev, st, out => handle(ev, st, out); });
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

// A connection: what it read of the server's frames, not yet parsed, and
// what they said.
struct Client {
    kind:    i64,
    variant: i64,
    s:       http::Socket,
    secure:  bool,
    conn:    tls::Conn,
    pend:    u8[32768] = [0; 32768],
    plen:    i64       = 0,
    // RST_STREAM's code for streams 1 and 3, or -1; whether stream 3 was
    // answered, and DATA came on stream 3; whether the connection ended; when
    // the client last opened the window, and whether it ended its upload.
    reset:    i64  = -1,
    reset3:   i64  = -1,
    answered: bool = false,
    got3:     bool = false,
    ended:    bool = false,
    last:     i64  = 0,
    uploaded: bool = false,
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
        let n = http::recv(c.s, buf, 5000);
        assert(n > 0);
        tls::feed(c.conn, buf[..n]);
    }
    assert(tls::alpn(c.conn) == "h2");
}

// Sends frames, sealed over TLS.
fn write(c: Client&, frames: const u8[:]) {
    guard !c.ended else { return; }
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
        if f.kind == http::H2_RST_STREAM && f.stream == 1 { c.reset = f.error; }
        if f.kind == http::H2_RST_STREAM && f.stream == 3 { c.reset3 = f.error; }
        if f.kind == http::H2_DATA && f.stream == 3 && f.data.len > 0 { c.got3 = true; }
        if f.kind == http::H2_DATA && f.stream == 3 && f.flags & http::H2_END_STREAM != 0 { c.answered = true; }
        if f.kind == http::H2_GOAWAY { c.ended = true; }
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

fn request(out: u8[>..]&, enc: http::HpackTable&, id: i64, method: const u8[:], path: const u8[:], end: bool) {
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", method);
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", path);
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, id, fb, end);
}

fn open(port: i32, kind: i64, variant: i64, ctx: tls::Context) -> Client {
    let secure = variant % 2 == 1;
    var c = Client { kind: kind, variant: variant, s: dial(port + variant as i32), secure: secure, conn: tls::Conn { .. } };
    if secure {
        c.conn = tls::connect(ctx, "localhost");
        handshake(c);
    }
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    let window = if kind == BESIDE { 100 } else if kind == CONN || kind == SHARED { http::H2_MAX_WINDOW } else { 0 };
    http::h2_write_settings(out, http::H2Settings { initial_window_size: window, .. });
    var enc = http::hpack_table();
    request(out, enc, 1, "GET", str("/", 4 * kind + variant), true);
    if kind == BESIDE { request(out, enc, 3, "POST", "/count", false); }
    if kind == SHARED { request(out, enc, 3, "GET", str("/", 4 * kind + variant), true); }
    write(c, out);
    c.last = http::net_clock_ms();
    return c;
}

// What c sends each tick: BESIDE's upload, and the TRICKLEs' byte of window.
fn tick(c: Client&, elapsed: i64) {
    var out: u8[>..] = [];
    if c.kind == BESIDE && !c.uploaded {
        c.uploaded = elapsed >= UPLOAD_MS;
        http::h2_write_data(out, 3, if c.uploaded { "" } else { "0123456789" }, c.uploaded);
    }
    let now = http::net_clock_ms();
    if (c.kind == TRICKLE || c.kind == TRICKLE_MORE) && now - c.last >= TRICKLE_MS {
        http::h2_write_window_update(out, 1, 1);
        c.last = now;
    }
    if c.kind == SHARED && now - c.last >= SHARED_MS {
        http::h2_write_window_update(out, 0, 16384);
        c.last = now;
    }
    if out.len > 0 { write(c, out); }
}

// The server's closed, asked over HTTP/1.1.
fn look(port: i32) -> u8[>..] {
    var s = dial(port);
    assert(http::send_all(s, "GET /closed HTTP/1.1\r\nHost: x\r\n\r\n", 1000).code == 0);
    var buf: u8[4096] = [0; 4096];
    let n = http::recv(s, buf, 5000);
    http::hangup(s);
    assert(n > 0);
    return str(buf[find(buf, "\r\n\r\n") + 4..n]);
}

fn describe(c: const Client&, closes: u8) -> u8[>..] {
    var line: u8[>..] = [];
    if c.reset < 0 { line.append("not reset"); }
    else if c.reset == http::H2_CANCEL { line.append("reset CANCEL"); }
    else { format(line, "reset ", c.reset); }
    if closes == 'c' { line.append(", CLOSED"); }
    if c.kind == BESIDE { line.append(if c.answered { ", upload answered" } else { ", upload not answered" }); }
    if c.kind == SHARED {
        if c.reset3 < 0 { line.append(", stream 3 not reset"); }
        else { format(line, ", stream 3 reset ", c.reset3); }
        line.append(if c.got3 { ", stream 3 moved" } else { ", stream 3 got nothing" });
    }
    if c.ended { line.append(", connection ended"); }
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
    let sctx, sok = tls::server(chain, key, ["h2"]);
    let cctx, cok = tls::client_trusting(chain, ["h2"]);
    assert(sok && cok);

    // Below the ephemeral ports (32768 up), where another test's client blocks the bind.
    let port = 20000 + (random_seed() % 9000) as i32;
    var cfg = http::Config { address: "127.0.0.1", port: port, workers: 1, idle_ms: 60000, write_ms: WRITE_MS,
                             mail_slots: 64, max_waiting: 64, .. };
    cfg.listeners.push(http::Listener { port: port + 1, tls: true, .. });
    var other = cfg;
    other.port = port + 2;
    other.listeners[0].port = port + 3;
    let a = thread_spawn(on_epoll, cfg, sctx);
    let b = thread_spawn(on_ring, other, sctx);

    var clients: Client[>..] = [];
    for kind in KINDS { for v in 4 { clients.push(open(port, kind, v, cctx)); } }
    let start = http::net_clock_ms();
    while http::net_clock_ms() - start < RUN_MS {
        sleep_ms(TICK_MS);
        let elapsed = http::net_clock_ms() - start;
        for &c in clients {
            take(c);
            tick(c, elapsed);
        }
    }
    var closes: u8[..32][2] = [[], []];
    for k in 2 { closes[k].append(look(port + 2 * k as i32)); }
    print("serve_epoll h2c, TLS; serve h2c, TLS:");
    for kind in KINDS {
        var line = str("  ", NAMES[kind], ":");
        for v in 4 {
            let c .= clients[4 * kind + v];
            format(line, if v == 0 { " " } else { "; " }, describe(c, closes[v / 2][4 * kind + v]));
        }
        print(line);
    }
    for &c in clients {
        if c.secure { tls::free(c.conn); }
        http::hangup(c.s);
    }
    http::stop();
    thread_wait(a);
    thread_wait(b);
    tls::free(sctx);
    tls::free(cctx);
}
