// A body over HTTP/3 comes in pieces of at most H3_BODY_MAX, 65,535 bytes, on
// serve, its emulated ring, and serve_epoll, however much of it is ready:
// what a wait held, what hold_input held within a wait that takes the body,
// what comes with no wait, and what was gathered before REQUEST, here with a
// max_head of 300,000. The exchange may hold again after each piece: later,
// or hold_input, at one BODY stops the next until its wait ends. A body that
// fits max_head still comes whole.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@05807d55ed493c47ff70e686040b8aac9680e09f";
import http.quic;
import http.tls;
import http.h3;

let LONG = 900000;

struct St {
    path:   u8[..16] = "",
    total:  i64      = 0,
    pieces: i64      = 0,
    most:   i64      = 0,
    // BODY events since the last wait began, and the most of any.
    since: i64 = 0,
    burst: i64 = 0,
}

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST {
        if ev.whole {
            http::respond(out, 200, "text/plain", str("whole ", ev.data.len));
            return;
        }
        st.path.append(ev.req.target);
        if st.path == "/flows" { return; }
        // Long enough for the window to fill.
        http::later(out, 400);
        if st.path == "/hold" { http::take_input(out); }
    } else if ev.kind == http::BODY {
        st.total += ev.data.len;
        st.pieces++;
        st.most = max(st.most, ev.data.len);
        st.since++;
        st.burst = max(st.burst, st.since);
        if st.path == "/again" { http::later(out, 5); }
        if st.path == "/hold" { http::hold_input(out); }
    } else if ev.kind == http::TIMEOUT {
        st.since = 0;
        if st.path == "/hold" {
            http::later(out, 5);
            http::take_input(out);
        }
    } else if ev.kind == http::END {
        var line: u8[>..] = [];
        format(line, st.total, " bytes, ");
        if st.most > http::H3_BODY_MAX { format(line, "a piece of ", st.most); } else { line.append("no piece over 65535"); }
        if st.path != "/flows" && st.most == http::H3_BODY_MAX { line.append(", one of it"); }
        if st.path == "/again" || st.path == "/hold" { format(line, ", ", st.burst, " a wait"); }
        http::respond(out, 200, "text/plain", line);
    }
}

thread_fn worker(cfg: http::Config, ctx: tls::Context, epoll: bool) {
    var t = http::tls_server(ctx);
    var q = http::h3_server(St { .. });
    let e = if epoll { http::serve_epoll(cfg, St { .. }, t, q) { ev, st, out => handle(ev, st, out); } }
            else { http::serve(cfg, St { .. }, t, q) { ev, st, out => handle(ev, st, out); } };
    if e.code != 0 { http::report(e); }
    http::release(t);
}

fn ask(c: h3client::Client&, id: i64, path: const u8[:], n: i64) {
    h3client::request(c, id, "POST", path, false);
    // One DATA frame, so that its pieces are the server's.
    h3client::body(c, id, 'u', n, true);
    h3client::until(c, 10000) { h3client::over(h3client::stream(it, id)) };
    print("  ", path, " ", n, ": ", h3client::answer(c, id));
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
    let port = check::ports(3);
    let names = ["serve", "serve, emulated", "serve_epoll"];
    var threads: i64[>..] = [];
    for name, i in names {
        let cfg = http::Config { address: "127.0.0.1", port: port + i as i32, tls: true, h3: true, workers: 1, mail_slots: 16,
                                 max_waiting: 16, max_head: 300000, emulate_ring: i == 1, .. };
        http::exit_on_error(http::open_listeners(cfg));
        threads.push(thread_spawn(worker, cfg, ctx, i == 2));
        print(name);
        for path in ["/held", "/again", "/hold", "/flows"] {
            // A connection each, whose window is whole.
            var c = h3client::connected(ctx, cfg.port, h3client::Hello { .. });
            ask(c, 0, path, LONG);
            h3client::leave(c);
            h3client::close(c);
        }
        var c = h3client::connected(ctx, cfg.port, h3client::Hello { .. });
        ask(c, 0, "/held", 250000);
        h3client::leave(c);
        h3client::close(c);
    }
    http::stop();
    for t in threads { thread_wait(t); }
    tls::free(ctx);
}
