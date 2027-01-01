// A stream whose client gave it credit keeps its response while another's
// output holds the socket, on every loop, over h2c and TLS, for longer than write_ms. Each client
// asks for a response whose window is shut, then for one of BIG bytes with its
// window wide, written whole or through MORE, gives the first its credit at
// once, and reads at a steady rate that takes the second several times
// write_ms. Another client reads nothing for longer than write_ms after it. The loops act on the credit only once
// the socket takes more, so it isn't the client that holds the first
// (h2_stalled). Every connection runs at once.
// Windows lacks serve_epoll.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;

let WRITE_MS = 2000;
let HELD = 100000;
let BIG = 24000000;
// Bytes a millisecond: BIG takes 8 s.
let RATE = 3000;
let WAIT_MS = 30000;
// When a client that pauses starts to read.
let READ_MS = 6000;
let PIECE = 65536;

struct St { left: i64 = 0 }

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST && ev.req.target == "/more" {
        st.left = BIG;
        http::begin(out, 200, -1);
        return;
    }
    guard ev.kind == http::REQUEST || ev.kind == http::MORE else { return; }
    var body: u8[>..] = [];
    if ev.kind == http::REQUEST {
        body.resize(if ev.req.target == "/held" { HELD } else { BIG }, 'b');
        http::respond(out, 200, "text/plain", body);
        return;
    }
    body.resize(min(st.left, PIECE), 'm');
    st.left -= body.len;
    http::send(out, body);
    if st.left == 0 { http::end(out); }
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

// A connection: what it read of the server's frames, not yet parsed, and what
// they said of streams 1 and 3.
struct Client {
    s:      http::Socket,
    secure: bool,
    conn:   tls::Conn,
    pend:   u8[32768] = [0; 32768],
    plen:   i64       = 0,
    read:   i64       = 0,
    bytes:  i64[2]    = [0; 2],
    whole:  bool[2]   = [false; 2],
    reset:  i64[2]    = [-1; 2],
    ended:  bool      = false,
    pauses: bool      = false,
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
        let k = f.stream / 2;
        if f.kind == http::H2_DATA {
            c.bytes[k] += f.data.len;
            if f.flags & http::H2_END_STREAM != 0 { c.whole[k] = true; }
        }
        if f.kind == http::H2_RST_STREAM { c.reset[k] = f.error; }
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

fn open(port: i32, secure: bool, path: const u8[:], ctx: tls::Context) -> Client {
    var c = Client { s: dial(port), secure: secure, conn: tls::Conn { .. } };
    if secure {
        c.conn = tls::connect(ctx, "localhost");
        handshake(c);
    }
    var enc = http::hpack_table();
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { initial_window_size: 0, .. });
    http::h2_write_window_update(out, 0, http::H2_MAX_WINDOW - http::H2_INITIAL_WINDOW);
    request(out, enc, 1, "/held");
    request(out, enc, 3, path);
    http::h2_write_window_update(out, 3, http::H2_MAX_WINDOW);
    write(c, out);
    http::hpack_free(enc);
    return c;
}

// Gives the stream that waits its credit.
fn credit(c: Client&) {
    var out: u8[>..] = [];
    http::h2_write_window_update(out, 1, HELD);
    write(c, out);
}

fn describe(c: const Client&, k: i64, want: i64) -> u8[>..] {
    if c.reset[k] == http::H2_CANCEL { return str("reset CANCEL"); }
    if c.reset[k] >= 0 { return str("reset ", c.reset[k]); }
    if c.whole[k] && c.bytes[k] == want { return str("whole"); }
    return str(c.bytes[k], " bytes", if c.ended { ", connection ended" } else { "" });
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
    let paths = ["/whole", "/more"];
    let kinds = check::loops();
    let port = check::ports(2 * kinds.len as i32);
    var ids:     i64[>..]    = [];
    var clients: Client[>..] = [];
    let PER = 6;
    for kind, k in kinds {
        let own = port + 2 * k as i32;
        var cfg = http::Config { address: "127.0.0.1", port: own, workers: 1, write_ms: WRITE_MS, .. };
        cfg.listeners.push(http::Listener { port: own + 1, tls: true, .. });
        ids.push(thread_spawn(worker, cfg, sctx, kind));
        for secure in 2 { for path in paths { clients.push(open(own + secure as i32, secure == 1, path, cctx)); } }
        for secure in 2 {
            clients.push(open(own + secure as i32, secure == 1, "/whole", cctx));
            clients.last().pauses = true;
        }
    }
    // Once their sockets are full.
    sleep_ms(200);
    for &c in clients { credit(c); }
    let start = http::net_clock_ms();
    loop {
        let elapsed = http::net_clock_ms() - start;
        var going = false;
        for &c in clients {
            take(c, (elapsed - (if c.pauses { READ_MS } else { 0 })) * RATE - c.read);
            if !c.ended && !(c.whole[1] && (c.whole[0] || c.reset[0] >= 0)) { going = true; }
        }
        guard going && elapsed < WAIT_MS else { break; }
        sleep_ms(2);
    }
    for kind, k in kinds {
        print(names[kind]);
        for j in PER {
            let c .= clients[PER * k + j];
            print("  ", if c.secure { "TLS" } else { "h2c" }, if c.pauses { ", pausing, beside " } else { ", beside " }, paths[if c.pauses { 0 } else { j % 2 }][1..], ": the stream given credit ", describe(c, 0, HELD),
                  ", the other ", describe(c, 1, BIG));
        }
    }
    for &c in clients {
        if c.secure { tls::free(c.conn); }
        http::hangup(c.s);
    }
    http::stop();
    for id in ids { thread_wait(id); }
    tls::free(sctx);
    tls::free(cctx);
}
