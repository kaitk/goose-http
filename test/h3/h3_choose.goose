// The program's chooser on HTTP/3, on serve and serve_epoll. The context a
// connection is accepted from is a placeholder, which doesn't offer h3: only
// the one the chooser moves it to counts, for the certificate and for the
// protocol. A name left at the placeholder, or moved to a context for
// acme-tls/1 alone, fails with no_application_protocol (0x178), and a
// refused one, or no name, with unrecognized_name (0x170). A ClientHello in
// two packets, one of them sent twice, asks once; TCP's connections and
// QUIC's ask the worker's one chooser.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;
import http.h3;

struct Chooser { a: tls::Context, b: tls::Context, challenge: tls::Context, asked: i64 = 0 }

// The chooser's count, for the handler.
var asked: i64 = 0;

fn http::tls_hello(c: Chooser&, conn: tls::Conn) -> bool {
    c.asked++;
    asked = c.asked;
    let name = tls::server_name(conn);
    if name == "a.test" { tls::use_context(conn, c.a); }
    if name == "b.test" { tls::use_context(conn, c.b); }
    if name == "acme.test" { tls::use_context(conn, c.challenge); }
    return name.len > 0 && name != "other.test";
}

fn answer(ev: http::Event, out: http::Reply) {
    http::whole(ev, out) { req, body, o => http::respond(o, 200, "text/plain", str("hellos ", asked)); };
}

thread_fn worker(cfg: http::Config, ctx: tls::Context, chooser: Chooser, epoll: bool) {
    var server = http::tls_server(ctx, chooser);
    var h3 = http::h3_server();
    let e = if epoll {
        http::serve_epoll(cfg, false, server, h3) { ev, st, out => answer(ev, out); }
    } else {
        http::serve(cfg, false, server, h3) { ev, st, out => answer(ev, out); }
    };
    http::release(server);
    http::exit_on_error(e);
}

// A certificate for name, in PEM and its DER, and a context that offers
// protocols.
fn made(name: const u8[:], protocols: const u8[:][:], pem: u8[>..]&) -> tls::Context {
    var key: u8[>..] = [];
    let failed = tls::run() {
        let k = tls::key_generate(tls::P256);
        pem = tls::self_signed(k, [name], 1);
        key = tls::key_pem(k);
        tls::free(k);
    };
    assert(failed.len == 0);
    let ctx, ok = tls::server(pem, key, protocols);
    assert(ok);
    return ctx;
}

// Whether der is pem's certificate.
fn same(der: const u8[:], pem: const u8[:]) -> bool {
    var bytes: u8[>..] = [];
    var line = 0;
    var bits: i64 = 0;
    var n = 0;
    each_split(pem, "\n") {
        if it.len > 0 && it[0] != '-' {
            for b in it {
                let v: i64 = if b >= 'A' && b <= 'Z' { b - 'A' } else if b >= 'a' && b <= 'z' { b - 'a' + 26 }
                             else if b >= '0' && b <= '9' { b - '0' + 52 } else if b == '+' { 62 } else if b == '/' { 63 } else { -1 };
                if v >= 0 {
                    bits = (bits << 6 | v) & 0xffffff;
                    n += 6;
                    if n >= 8 {
                        n -= 8;
                        bytes.push((bits >> n) as! u8);
                    }
                }
            }
        }
    };
    return der.len > 0 && der == bytes;
}

// A TLS handshake over TCP for name: whether it finishes.
fn over_tcp(port: i32, pem: const u8[:], name: const u8[:]) -> bool {
    let ctx, ok = tls::client_trusting(pem, ["http/1.1"]);
    let s, e = http::connect("127.0.0.1", port, 5000);
    assert(ok && e.code == 0);
    let c = tls::connect(ctx, name);
    var wire: u8[16384] = [0; 16384];
    var r = 0;
    loop {
        r = tls::handshake(c);
        loop {
            let n = tls::drain(c, wire);
            guard n > 0 else { break; }
            assert(http::send_all(s, wire[..n], 5000).code == 0);
        }
        guard r == tls::WANT_INPUT else { break; }
        let n = http::recv(s, wire, 5000);
        guard n > 0 else { break; }
        tls::feed(c, wire[..n]);
    }
    tls::free(c);
    tls::free(ctx);
    http::hangup(s);
    return r == 0;
}

fn main() {
    var base: u8[>..] = [];
    var a:    u8[>..] = [];
    var b:    u8[>..] = [];
    var acme: u8[>..] = [];
    let ctx = made("placeholder", ["http/1.1"], base);
    assert(tls::choose_context(ctx));
    let chooser = Chooser {
        a:         made("a.test", ["h3", "h2", "http/1.1"], a), b: made("b.test", ["h3", "h2", "http/1.1"], b),
        challenge: made("acme.test", ["acme-tls/1"], acme),
    };
    let port = check::ports(2);
    var threads: i64[>..] = [];
    for i in 2 {
        let cfg = http::Config { address: "127.0.0.1", port: port + i as i32, workers: 1, tls: true, h3: true, .. };
        http::exit_on_error(http::open_listeners(cfg));
        threads.push(thread_spawn(worker, cfg, ctx, chooser, i == 1));
    }
    for i in 2 {
        print(if i == 0 { "serve" } else { "serve_epoll" });
        let at = port + i as i32;
        for h in [
            h3client::Hello { name: "a.test", .. },
            h3client::Hello { name: "b.test", .. },
            h3client::Hello { name: "a.test", split: true, .. },
            h3client::Hello { name: "other.test", .. },
            h3client::Hello { name: "", .. },
            h3client::Hello { name: "none.test", .. },
            h3client::Hello { name: "acme.test", .. },
            h3client::Hello { name: "acme.test", alpn: "acme-tls/1", .. },
            h3client::Hello { name: "acme.test", alpn: "h3,acme-tls/1", .. },
            h3client::Hello { name: "a.test", alpn: "h2", .. },
            h3client::Hello { name: "b.test", alpn: "hq-interop,h3", .. },
        ] {
            var c = h3client::connected(ctx, at, h);
            print("  '", h.name, "' offering ", h.alpn, if h.split { ", split" } else { "" }, ":");
            if c.closed {
                print("    refused by the ", if c.closed_app { "application" } else { "transport" }, " with ", c.code);
            } else {
                let who = if same(c.cert, a) { "a's" } else if same(c.cert, b) { "b's" } else { "another" };
                print("    ", who, " certificate, ALPN ", c.alpn, ", parameters ", c.params.len > 0, ", ", h3client::get(c, 0, "/"),
                      ", tickets ", c.tickets > 0);
                h3client::leave(c);
            }
            h3client::close(c);
        }
        print("  b.test over TCP: ", over_tcp(at, b, "b.test"));
        var c = h3client::connected(ctx, at, h3client::Hello { name: "a.test", .. });
        print("  then ", h3client::get(c, 0, "/"));
        // Or the stop waits grace_ms for it.
        h3client::leave(c);
        h3client::close(c);
    }
    http::stop();
    for t in threads { thread_wait(t); }
    for x in [chooser.a, chooser.b, chooser.challenge, ctx] { tls::free(x); }
}
