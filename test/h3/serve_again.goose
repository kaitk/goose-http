// A serve that fails as it opens an HTTP/3 listener, its UDP port taken, then
// another on the same thread, on both loops: the second goes by its own
// Config, so that max_conns holds its clients to one, whichever listener
// failed: another takes the first's place.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;
import http.h3;

fn serve(cfg: http::Config, ctx: tls::Context, epoll: bool) -> http::Error {
    var t = http::tls_server(ctx);
    var q = http::h3_server();
    let e = if epoll { http::serve_epoll(cfg, t, q) { req, body, out => http::respond(out, 200, "text/plain", "hello"); } }
            else { http::serve(cfg, t, q) { req, body, out => http::respond(out, 200, "text/plain", "hello"); } };
    http::release(t);
    return e;
}

thread_fn worker(bad: http::Config, cfg: http::Config, ctx: tls::Context, epoll: bool) {
    let e = serve(bad, ctx, epoll);
    print(if epoll { "serve_epoll" } else { "serve" }, ": fails at ", e.call, ", the first's port ", e.port == bad.port);
    let e2 = serve(cfg, ctx, epoll);
    if e2.code != 0 { http::report(e2); }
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
    let ctx, made = tls::server(chain, key, ["h3"]);
    assert(made);
    let any, ok = http::address("127.0.0.1");
    assert(ok);
    var threads: i64[>..] = [];
    let port = check::ports(12);
    for i in 4 {
        // Listeners at two ports, one of them taken, and then at a third.
        let at = port + 3 * i as i32;
        let first = i % 2 == 0;
        let taken = http::net_udp_open(any.ip, if first { at } else { at + 1 }, 0);
        assert(taken >= 0);
        var bad = http::Config { address: "127.0.0.1", port: at, tls: true, h3: true, workers: 1, max_conns: 64, .. };
        bad.listeners.push(http::Listener { port: at + 1, tls: true, h3: true });
        let cfg = http::Config { address: "127.0.0.1", port: at + 2, tls: true, h3: true, workers: 1, max_conns: 1, .. };
        threads.push(thread_spawn(worker, bad, cfg, ctx, i >= 2));
        // The client's Initial is lost until the second serve listens.
        var a = h3client::open(ctx, at + 2, h3client::Hello { .. });
        for n in 100 {
            let up = h3client::until(a, 100) { it.confirmed };
            if up { break; }
            if a.dcid == a.odcid { h3client::again(a); }
        }
        print("  one client ", h3client::get(a, 0, "/"));
        var b = h3client::open(ctx, at + 2, h3client::Hello { .. });
        // It takes the first's place, once the loop has seen that one is
        // quiet: its Initials go again until then.
        for n in 50 {
            let up = h3client::until(b, 100) { it.confirmed };
            if up { break; }
            if b.dcid == b.odcid { h3client::again(b); }
        }
        h3client::until(a, 1000) { it.closed };
        print("  another past max_conns taken ", b.confirmed, ", the first closed ", a.closed);
        h3client::leave(b);
        h3client::close(a);
        h3client::close(b);
        http::net_close(taken);
    }
    http::stop();
    for t in threads { thread_wait(t); }
    tls::free(ctx);
}
