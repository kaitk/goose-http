// A connection whose ALPN chose acme-tls/1 ends with its handshake (RFC 8737):
// serve and serve_epoll send close_notify and close, and never call the
// handler, whether the client sends nothing after its Finished, a request in
// the same flight, or HTTP/2's preface. Another protocol's connection to the
// same port is served.
namespace acme_close;

import std;
import os;
import http from "../../../";
import check from "../../";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;

thread_fn worker(cfg: http::Config, ctx: tls::Context, epoll: bool) {
    var server = http::tls_server(ctx);
    fn handle(req, out) {
        print("    handled ", req.target);
        http::respond(out, 200, "text/plain", "served");
    }
    let e = if epoll { http::serve_epoll(cfg, server) { req, body, out => handle(req, out); } }
            else { http::serve(cfg, server) { req, body, out => handle(req, out); } };
    http::release(server);
    http::exit_on_error(e);
}

// Offers protocol, sends early in the flight that ends the handshake, and
// says how the server ends the connection.
fn client(port: i32, trusted: const u8[:], protocol: const u8[:], early: const u8[:], what: const u8[:]) {
    let ctx, ok = tls::client_trusting(trusted, [protocol]);
    assert(ok);
    let s, e = http::connect("127.0.0.1", port, 5000);
    http::exit_on_error(e);
    let c = tls::connect(ctx, "localhost");
    var wire: u8[16384] = [0; 16384];
    // Everything c has to send, in one send.
    fn flush() {
        var all: u8[>..] = [];
        loop {
            let n = tls::drain(c, wire);
            guard n > 0 else { break; }
            all.append(wire[..n]);
        }
        if all.len > 0 { http::send_all(s, all, 5000); }
    }
    loop {
        let r = tls::handshake(c);
        guard r == tls::WANT_INPUT else { assert(r == 0); break; }
        flush();
        let n = http::recv(s, wire, 10000);
        assert(n > 0);
        tls::feed(c, wire[..n]);
    }
    print("  ", tls::alpn(c), ", ", what, ":");
    if early.len > 0 { assert(tls::write(c, early) == early.len); }
    flush();
    var got:   u8[>..]  = [];
    var plain: u8[4096] = [0; 4096];
    var end = "nothing";
    loop {
        let r = tls::read(c, plain);
        if r > 0 { got.append(plain[..r]); continue; }
        if r == tls::CLOSED { end = "close_notify"; break; }
        guard r == tls::WANT_INPUT else { end = "a failure"; break; }
        let n = http::recv(s, wire, 10000);
        guard n > 0 else { break; }
        tls::feed(c, wire[..n]);
    }
    let after = http::recv(s, wire, 10000);
    let line = find(got, "\r\n");
    print("    got '", if line < 0 { got[..] } else { got[..line] }, "', then ", end, ", then ",
          if after == 0 { "the close" } else { "something else" });
    tls::free(c);
    tls::free(ctx);
    http::hangup(s);
}

thread_fn run() {
    var chain: u8[>..] = [];
    var key:   u8[>..] = [];
    let failed = tls::run() {
        let k = tls::key_generate(tls::P256);
        chain = tls::self_signed(k, ["localhost"], 1);
        key = tls::key_pem(k);
        tls::free(k);
    };
    assert(failed.len == 0);
    let ctx, ok = tls::server(chain, key, ["acme-tls/1", "http/1.1"]);
    assert(ok);
    let port = check::ports(2);
    let request = "GET /early HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
    var ids: i64[>..] = [];
    for epoll in 2 {
        let at = port + epoll as i32;
        let cfg = http::Config { address: "127.0.0.1", port: at, workers: 1, tls: true, .. };
        http::exit_on_error(http::open_listeners(cfg));
        ids.push(thread_spawn(worker, cfg, ctx, epoll == 1));
        print(["serve:", "serve_epoll:"][epoll]);
        client(at, chain, "acme-tls/1", "", "nothing after the handshake");
        client(at, chain, "acme-tls/1", request, "a request behind the Finished");
        client(at, chain, "acme-tls/1", "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", "h2's preface behind it");
        client(at, chain, "http/1.1", request, "a request behind the Finished");
    }
    http::stop();
    for id in ids { thread_wait(id); }
    tls::free(ctx);
}
