// What a client sends is seen while a long response goes on, on every loop, over
// h2c and TLS. Each client asks for a response without an end, written through
// MORE with its window wide, and reads it steadily, slowly or as fast as it
// comes. After a second it asks for two bytes, and then resets the first
// stream. The answer comes behind what the socket held, and once the reset is
// seen no more is written. Every connection runs at once.
// Windows lacks serve_epoll.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;

// Bytes a millisecond.
let RATES: i64[2] = [3000, 30000];
let WAIT_MS = 6000;
let PIECE = 65536;
// More than the sockets hold.
let AHEAD = 16000000;

fn handle(ev: http::Event, out: http::Reply) {
    if ev.kind == http::REQUEST && ev.req.target == "/more" {
        http::begin(out, 200, -1);
        return;
    }
    if ev.kind == http::REQUEST {
        http::respond(out, 200, "text/plain", "ok");
        return;
    }
    guard ev.kind == http::MORE else { return; }
    var body: u8[>..] = [];
    body.resize(PIECE, 'm');
    http::send(out, body);
}

thread_fn worker(cfg: http::Config, ctx: tls::Context, kind: i64) {
    var server = http::tls_server(ctx);
    var own = cfg;
    own.emulate_ring = kind == 2;
    let e = if kind == 0 { http::serve_epoll(own, false, server) { ev, st, out => handle(ev, out); } }
            else { http::serve(own, false, server) { ev, st, out => handle(ev, out); } };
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

// A connection: what it read of the server's frames, not yet parsed, the bytes of
// the long response, and how many of them came before the short one, and before
// and after the reset.
struct Client {
    s:      http::Socket,
    secure: bool,
    rate:   i64,
    conn:   tls::Conn,
    enc:    http::HpackTable,
    pend:   u8[32768] = [0; 32768],
    plen:   i64       = 0,
    read:   i64       = 0,
    long:   i64       = 0,
    asked:  i64       = -1,
    short:  i64       = -1,
    cut:    i64       = -1,
    last:   i64       = 0,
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

fn frames(c: Client&) {
    var used = 0;
    loop {
        let f, size, err = http::h2_parse(c.pend[used..c.plen], http::H2_MAX_FRAME_SIZE);
        guard size > 0 else { break; }
        used += size;
        if f.kind == http::H2_DATA && f.stream == 1 {
            c.long += f.data.len;
            c.last = http::net_clock_ms();
        }
        if f.kind == http::H2_DATA && f.stream == 3 { c.short = c.long; }
        if f.kind == http::H2_GOAWAY { c.ended = true; }
    }
    let rest = c.plen - used;
    for i in rest { c.pend[i] = c.pend[used + i]; }
    c.plen = rest;
}

// Reads up to most bytes, as long as the socket has some.
fn take(c: Client&, most: i64) {
    var wire: u8[16384] = [0; 16384];
    var left = most;
    while left > 0 && !c.ended {
        let n = http::recv(c.s, wire[..min(left, min(wire.len, c.pend.len - c.plen))]);
        if n == -http::EAGAIN { return; }
        if n == -http::EINTR { continue; }
        if n <= 0 {
            c.ended = true;
            return;
        }
        c.read += n;
        left -= n;
        if !c.secure {
            c.pend[c.plen..c.plen + n].move_from(wire[..n]);
            c.plen += n;
            frames(c);
            continue;
        }
        tls::feed(c.conn, wire[..n]);
        loop {
            let k = tls::read(c.conn, c.pend[c.plen..]);
            guard k > 0 else {
                if k != tls::WANT_INPUT { c.ended = true; }
                break;
            }
            c.plen += k;
            frames(c);
        }
    }
}

fn request(out: u8[>..]&, enc: http::HpackTable&, id: i64, path: const u8[:]) {
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", "GET");
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", path);
    http::hpack_encode(enc, fb, ":authority", "localhost");
    http::h2_write_headers(out, id, fb, true);
}

fn open(port: i32, secure: bool, rate: i64, ctx: tls::Context) -> Client {
    var c = Client { s: dial(port), secure: secure, rate: rate, conn: tls::Conn { .. }, enc: http::hpack_table() };
    if secure {
        c.conn = tls::connect(ctx, "localhost");
        handshake(c);
    }
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { initial_window_size: http::H2_MAX_WINDOW, .. });
    http::h2_write_window_update(out, 0, http::H2_MAX_WINDOW - http::H2_INITIAL_WINDOW);
    request(out, c.enc, 1, "/more");
    write(c, out);
    return c;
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
    let names = ["serve_epoll", "serve", "serve, emulated"];
    let kinds = check::loops();
    let port = check::ports(2 * kinds.len as i32);
    var ids:     i64[>..]    = [];
    var clients: Client[>..] = [];
    for kind, k in kinds {
        let own = port + 2 * k as i32;
        var cfg = http::Config { address: "127.0.0.1", port: own, workers: 1, .. };
        cfg.listeners.push(http::Listener { port: own + 1, tls: true, .. });
        ids.push(thread_spawn(worker, cfg, sctx, kind));
        for secure in 2 { for rate in RATES { clients.push(open(own + secure as i32, secure == 1, rate, cctx)); } }
    }
    let start = http::net_clock_ms();
    loop {
        let at = http::net_clock_ms();
        let elapsed = at - start;
        guard elapsed < WAIT_MS else { break; }
        for &c in clients {
            take(c, elapsed * c.rate - c.read);
            guard !c.ended && elapsed > 1000 else { continue; }
            var out: u8[>..] = [];
            if c.asked < 0 {
                c.asked = c.long;
                request(out, c.enc, 3, "/short");
            } else if c.short >= 0 && c.cut < 0 {
                c.cut = c.long;
                http::h2_write_rst_stream(out, 1, http::H2_CANCEL);
            }
            if out.len > 0 { write(c, out); }
        }
        sleep_ms(1);
    }
    let end = http::net_clock_ms();
    for kind, k in kinds {
        print(names[kind]);
        for j in 4 {
            let c .= clients[4 * k + j];
            print("  ", if c.secure { "TLS" } else { "h2c" }, ", ", if j % 2 == 0 { "a slow" } else { "a fast" }, " reader: answered meanwhile ",
                  c.short >= 0 && c.short - c.asked < AHEAD, ", the reset response stops ",
                  c.cut >= 0 && c.long - c.cut < AHEAD && end - c.last > 500, if c.ended { ", connection ended" } else { "" });
        }
    }
    for &c in clients {
        if c.secure { tls::free(c.conn); }
        http::hpack_free(c.enc);
        http::hangup(c.s);
    }
    http::stop();
    for id in ids { thread_wait(id); }
    tls::free(sctx);
    tls::free(cctx);
}
