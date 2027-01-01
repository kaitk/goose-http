// Config.head_first over HTTP/3, on serve_epoll and serve: a handler refuses on
// a request's head, before its body and before 100 Continue, and one it lets
// in is told to go on, and sends its body in pieces. Nothing marks an HTTP/3
// connection: trust is false there.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.quic;
import http.tls;
import http.h3;

fn handle(ev: http::Event, n: i64&, out: http::Reply) {
    if ev.kind == http::REQUEST && ev.req.target == "/no" {
        http::respond(out, 401, "text/plain", str("no, trusted ", out.trust()));
        return;
    }
    if ev.kind == http::BODY { n += ev.data.len; }
    if ev.kind == http::REQUEST && ev.whole || ev.kind == http::END {
        http::respond(out, 200, "text/plain", str("yes, trusted ", out.trust(), ", bytes ", n));
    }
}

thread_fn worker(cfg: http::Config, ctx: tls::Context, epoll: bool) {
    var t = http::tls_server(ctx);
    var fresh: i64 = 0;
    var q = http::h3_server(fresh);
    let e = if epoll { http::serve_epoll(cfg, fresh, t, q) { ev, st, out => handle(ev, st, out); } }
            else { http::serve(cfg, fresh, t, q) { ev, st, out => handle(ev, st, out); } };
    http::exit_on_error(e);
    http::release(t);
}

fn run(ctx: tls::Context, port: i32) {
    var c = h3client::connected(ctx, port, h3client::Hello { .. });
    print("  whole: ", h3client::get(c, 0, "/"));
    h3client::request(c, 4, "POST", "/no", false);
    h3client::until(c, 5000) { h3client::over(h3client::stream(it, 4)) };
    print("  refused before its body: ", h3client::answer(c, 4));
    h3client::request(c, 8, "POST", "/no", false, "", true);
    h3client::until(c, 5000) { h3client::over(h3client::stream(it, 8)) };
    print("  before 100 Continue: ", h3client::answer(c, 8));
    // Twice, as the loop remembers the last request's head.
    for i in 2 {
        let id: i64 = 12 + 4 * i;
        h3client::request(c, id, "POST", "/", false, "", true);
        h3client::until(c, 5000) { h3client::stream(it, id).bytes.len > 0 };
        print("  let in: ", h3client::answer(c, id));
        h3client::body(c, id, 'b', 5, true);
        h3client::until(c, 5000) { h3client::over(h3client::stream(it, id)) };
        print("  and then: ", h3client::answer(c, id));
    }
    // Or the stop waits grace_ms for it.
    h3client::leave(c);
    h3client::close(c);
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
    let port = check::ports(2);
    var threads: i64[>..] = [];
    for i in 2 {
        let cfg = http::Config { address: "127.0.0.1", port: port + i as i32, tls: true, h3: true, workers: 1,
                                 max_trusted: 4, head_first: true, .. };
        http::exit_on_error(http::open_listeners(cfg));
        threads.push(thread_spawn(worker, cfg, ctx, i == 0));
    }
    print("serve_epoll");
    run(ctx, port);
    print("serve");
    run(ctx, port + 1);
    http::stop();
    for t in threads { thread_wait(t); }
    tls::free(ctx);
}
