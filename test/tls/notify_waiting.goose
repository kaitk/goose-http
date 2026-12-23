// A TLS client that sends close_notify while its exchange waits with later,
// and keeps the TCP connection open: the connection closes, with CLOSED to
// the handler, rather than last as long as the wait. On both loops, over
// HTTP/1.1 and h2.
// Windows lacks serve_epoll.
import std;
import http from "../../";
import http.hpack;
import http.h2frame;
import tls from "github.com/kaitk/goose-tls@v0.0.11";
import http.tls;

let LINGER_MS = 300;

// The worker's exchanges that ended with CLOSED, over HTTP/1.1 and over h2.
var closed: i64[2] = [0; 2];

struct St { h2: i64 = -1 }

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST {
        if ev.req.target == "/closed" {
            http::respond(out, 200, "text/plain", str(closed[0], closed[1]));
            return;
        }
        st.h2 = if ev.req.target == "/h2" { 1 } else { 0 };
        http::later(out, 60000);
    } else if ev.kind == http::CLOSED && st.h2 >= 0 {
        closed[st.h2]++;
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

// Sends what c has to send on s.
fn flush(s: http::Socket, c: tls::Conn) {
    var buf: u8[16384] = [0; 16384];
    loop {
        let n = tls::drain(c, buf);
        guard n > 0 else { break; }
        assert(http::send_all(s, buf[..n], 1000).code == 0);
    }
}

struct Client { s: http::Socket, conn: tls::Conn }

// A request over protocol, whose exchange waits.
fn open(port: i32, protocol: const u8[:], chain: const u8[:]) -> Client {
    let ctx, ok = tls::client_trusting(chain, [protocol]);
    assert(ok);
    let c = Client { s: dial(port), conn: tls::connect(ctx, "localhost") };
    tls::free(ctx);
    var buf: u8[16384] = [0; 16384];
    loop {
        let r = tls::handshake(c.conn);
        flush(c.s, c.conn);
        guard r == tls::WANT_INPUT else { break; }
        let n = http::recv(c.s, buf, 5000);
        assert(n > 0);
        tls::feed(c.conn, buf[..n]);
    }
    var out: u8[>..] = [];
    if protocol == "h2" {
        out.append(http::H2_PREFACE);
        http::h2_write_settings(out, http::H2Settings { .. });
        var enc = http::hpack_table();
        var fb: u8[>..] = [];
        http::hpack_encode(enc, fb, ":method", "GET");
        http::hpack_encode(enc, fb, ":scheme", "https");
        http::hpack_encode(enc, fb, ":path", "/h2");
        http::hpack_encode(enc, fb, ":authority", "localhost");
        http::h2_write_headers(out, 1, fb, true);
    } else {
        out.append("GET /h1 HTTP/1.1\r\nHost: localhost\r\n\r\n");
    }
    assert(tls::write(c.conn, out) == out.len);
    flush(c.s, c.conn);
    return c;
}

fn look(port: i32) -> u8[>..] {
    var s = dial(port);
    assert(http::send_all(s, "GET /closed HTTP/1.1\r\nHost: x\r\n\r\n", 1000).code == 0);
    var buf: u8[4096] = [0; 4096];
    let n = http::recv(s, buf, 5000);
    http::hangup(s);
    assert(n > 0);
    return str(buf[find(buf, "\r\n\r\n") + 4..n]);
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
    let ctx, ok = tls::server(chain, key, ["h2", "http/1.1"]);
    assert(ok);
    // Below the ephemeral ports (32768 up), where another test's client blocks the bind.
    let port = 20000 + (random_seed() % 9000) as i32;
    var cfg = http::Config { address: "127.0.0.1", port: port, workers: 1, linger_ms: LINGER_MS, mail_slots: 64,
                             max_waiting: 64, .. };
    cfg.listeners.push(http::Listener { port: port + 1, tls: true, .. });
    var other = cfg;
    other.port = port + 2;
    other.listeners[0].port = port + 3;
    let a = thread_spawn(on_epoll, cfg, ctx);
    let b = thread_spawn(on_ring, other, ctx);
    var clients: Client[>..] = [];
    for k in 2 {
        for p in ["http/1.1", "h2"] { clients.push(open(port + 1 + 2 * k as i32, p, chain)); }
    }
    // Each request waits before its close_notify.
    sleep_ms(300);
    for c in clients {
        tls::shutdown(c.conn);
        flush(c.s, c.conn);
    }
    // linger_ms, and the sweep each second, with room for a loaded machine.
    sleep_ms(LINGER_MS + 2200);
    let names = ["serve_epoll", "serve"];
    for k in 2 {
        let l = look(port + 2 * k as i32);
        print(names[k], ": over HTTP/1.1 ", if l[0] == '1' { "closed" } else { "open" }, ", over h2 ",
              if l[1] == '1' { "closed" } else { "open" });
    }
    for &c in clients {
        tls::free(c.conn);
        http::hangup(c.s);
    }
    http::stop();
    thread_wait(a);
    thread_wait(b);
    tls::free(ctx);
}
