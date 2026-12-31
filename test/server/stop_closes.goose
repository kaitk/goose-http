// A stop whose grace_ms runs out while responses still go: every handler gets
// its CLOSED before serve returns, on every loop, over HTTP/1.1, h2c and TLS,
// and every client sees its connection end.
// Windows lacks serve_epoll.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;

let GRACE_MS = 500;
let PIECE = 65536;

// Each worker's own.
var begun:  i64 = 0;
var closed: i64 = 0;

fn handle(ev: http::Event, out: http::Reply) {
    if ev.kind == http::REQUEST {
        begun++;
        http::begin(out, 200, -1);
        return;
    }
    if ev.kind == http::CLOSED { closed++; }
    guard ev.kind == http::MORE else { return; }
    var body: u8[>..] = [];
    body.resize(PIECE, 'm');
    http::send(out, body);
}

thread_fn worker(cfg: http::Config, ctx: tls::Context, kind: i64) {
    let names = ["serve_epoll", "serve", "serve, emulated"];
    var server = http::tls_server(ctx);
    var own = cfg;
    own.emulate_ring = kind == 2;
    let e = if kind == 0 { http::serve_epoll(own, false, server) { ev, st, out => handle(ev, out); } }
            else { http::serve(own, false, server) { ev, st, out => handle(ev, out); } };
    http::exit_on_error(e);
    http::release(server);
    // One line at a time, in the loops' order.
    sleep_ms(300 * kind);
    print(names[kind], ": ", begun, " responses begun, ", closed, " closed");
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
    let sctx, sok = tls::server(chain, key, []);
    let cctx, cok = tls::client_trusting(chain, []);
    assert(sok && cok);
    let kinds = check::loops();
    let port = check::ports(3 * kinds.len as i32);
    var ids:   i64[>..]          = [];
    var socks: http::Socket[>..] = [];
    var conns: tls::Conn[>..]    = [];
    for kind, k in kinds {
        let own = port + 3 * k as i32;
        var cfg = http::Config { address: "127.0.0.1", port: own, workers: 1, grace_ms: GRACE_MS, .. };
        cfg.listeners.push(http::Listener { port: own + 1, tls: true, .. });
        cfg.listeners.push(http::Listener { port: own + 2, h2c: true, .. });
        ids.push(thread_spawn(worker, cfg, sctx, kind));
        let get = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n";
        let plain = dial(own);
        assert(http::send_all(plain, get, 1000).code == 0);
        socks.push(plain);

        var out: u8[>..] = [];
        var fb:  u8[>..] = [];
        var enc = http::hpack_table();
        out.append(http::H2_PREFACE);
        http::h2_write_settings(out, http::H2Settings { .. });
        http::hpack_encode(enc, fb, ":method", "GET");
        http::hpack_encode(enc, fb, ":scheme", "http");
        http::hpack_encode(enc, fb, ":path", "/");
        http::hpack_encode(enc, fb, ":authority", "localhost");
        // Two streams, whose windows of 64 KiB the first piece fills.
        http::h2_write_headers(out, 1, fb, true);
        fb.clear();
        http::hpack_encode(enc, fb, ":method", "GET");
        http::hpack_encode(enc, fb, ":scheme", "http");
        http::hpack_encode(enc, fb, ":path", "/");
        http::hpack_encode(enc, fb, ":authority", "localhost");
        http::h2_write_headers(out, 3, fb, true);
        http::hpack_free(enc);
        let two = dial(own + 2);
        assert(http::send_all(two, out, 1000).code == 0);
        socks.push(two);

        let s = dial(own + 1);
        var c = tls::connect(cctx, "localhost");
        var buf: u8[16384] = [0; 16384];
        loop {
            let r = tls::handshake(c);
            if r != tls::WANT_INPUT { assert(tls::write(c, get) == get.len); }
            loop {
                let n = tls::drain(c, buf);
                guard n > 0 else { break; }
                assert(http::send_all(s, buf[..n], 1000).code == 0);
            }
            guard r == tls::WANT_INPUT else { break; }
            let n = http::recv(s, buf, 5000);
            assert(n > 0);
            tls::feed(c, buf[..n]);
        }
        socks.push(s);
        conns.push(c);
    }
    sleep_ms(500);
    http::stop();
    for id in ids { thread_wait(id); }
    // Whatever the sockets held, and then an end or a reset.
    var ended = 0;
    var buf: u8[65536] = [0; 65536];
    for &s in socks {
        loop {
            let n = http::recv(s, buf, 3000);
            if n > 0 { continue; }
            if n == 0 || n == -http::ECONNRESET { ended++; }
            break;
        }
        http::hangup(s);
    }
    print("connections ended: ", ended == socks.len);
    for &c in conns { tls::free(c); }
    tls::free(sctx);
    tls::free(cctx);
}
