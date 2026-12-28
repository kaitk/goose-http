// A TLS client that pipelines 1,000 requests, whose responses are more than
// Config.max_queued holds, and then sends close_notify, keeping the TCP
// connection open, gets every response before the server's own close_notify,
// as a plain client that shuts its side does. On serve_epoll and on serve's
// ring, emulated ring, and direct descriptors.
// Windows lacks serve_epoll.
import std;
import http from "../../";
import check from "../";
import tls from "github.com/kaitk/goose-tls@bf2d6f471fd79b9391834226e51a39e3b308cf2d";
import http.tls;

struct St {}

fn handle(ev: http::Event, out: http::Reply) {
    if ev.kind == http::REQUEST {
        http::respond(out, 200, "text/plain", "n");
    }
}

let EPOLL = 0;
let RING = 1;
let EMULATED = 2;
let DIRECT = 3;

thread_fn worker(cfg: http::Config, ctx: tls::Context, kind: i64) {
    var c = cfg;
    c.emulate_ring = kind == EMULATED;
    c.ring_direct = kind == DIRECT;
    var server = http::tls_server(ctx);
    if kind == EPOLL {
        http::exit_on_error(http::serve_epoll(c, St {}, server) { ev, st, out => handle(ev, out); });
    } else {
        http::exit_on_error(http::serve(c, St {}, server) { ev, st, out => handle(ev, out); });
    }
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

// Sends what c has to send on s.
fn flush(s: http::Socket, c: tls::Conn) {
    var buf: u8[16384] = [0; 16384];
    loop {
        let n = tls::drain(c, buf);
        guard n > 0 else { break; }
        assert(http::send_all(s, buf[..n], 1000).code == 0);
    }
}

// The whole responses to what it sends, then close_notify, on a new
// connection, that came before the server's close_notify; -1 if that didn't
// come within 10 s.
fn answered(port: i32, chain: const u8[:], data: const u8[:]) -> i64 {
    let ctx, ok = tls::client_trusting(chain, ["http/1.1"]);
    assert(ok);
    let s = dial(port);
    let conn = tls::connect(ctx, "localhost");
    tls::free(ctx);
    var buf: u8[16384] = [0; 16384];
    loop {
        let r = tls::handshake(conn);
        flush(s, conn);
        guard r == tls::WANT_INPUT else { break; }
        let n = http::recv(s, buf, 5000);
        assert(n > 0);
        tls::feed(conn, buf[..n]);
    }
    assert(tls::write(conn, data) == data.len);
    tls::shutdown(conn);
    flush(s, conn);
    var plain: u8[>..] = [];
    let until = http::net_clock_ms() + 10000;
    var closed = false;
    while !closed && http::net_clock_ms() < until {
        let n = http::recv(s, buf, 100);
        if n == -http::EAGAIN || n == -http::EINTR || n == -http::ETIMEDOUT { continue; }
        guard n > 0 else { break; }
        tls::feed(conn, buf[..n]);
        loop {
            let r = tls::read(conn, buf);
            if r > 0 {
                plain.append(buf[..r]);
                continue;
            }
            closed = r == tls::CLOSED;
            break;
        }
    }
    tls::free(conn);
    http::hangup(s);
    guard closed else { return -1; }
    var count = 0;
    var at = 0;
    loop {
        let k = find(plain[at..], "Content-Length: 1\r\n\r\nn");
        guard k >= 0 else { break; }
        count++;
        at += k + 1;
    }
    return count;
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
    let ctx, ok = tls::server(chain, key, ["http/1.1"]);
    assert(ok);
    var many: u8[>..] = [];
    for i in 1000 { many.append("GET /n HTTP/1.1\r\nHost: x\r\n\r\n"); }
    let port = check::ports(8);
    let names = ["serve_epoll", "serve", "serve, emulated", "serve, direct descriptors"];
    var w: i64[>..] = [];
    for kind in 4 {
        let p = port + 2 * kind as i32;
        var cfg = http::Config { address: "127.0.0.1", port: p, workers: 1, mail_slots: 64, max_waiting: 64, .. };
        cfg.listeners.push(http::Listener { port: p + 1, tls: true, .. });
        w.push(thread_spawn(worker, cfg, ctx, kind));
    }
    for kind in 4 {
        print(names[kind], ": ", answered(port + 2 * kind as i32 + 1, chain, many), " of 1,000 answered");
    }
    http::stop();
    for t in w { thread_wait(t); }
    tls::free(ctx);
}
