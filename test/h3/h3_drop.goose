// drop_input over HTTP/3, on serve, its emulated ring, and serve_epoll: a
// response that begins before the upload's end goes out whole, through MORE,
// with no BODY or END after the drop, and the client is told to stop at once
// with H3_NO_ERROR, once. It may answer with its RESET_STREAM, which cancels
// nothing, or send the rest, which is thrown away and gives the connection
// its credit back; what it sends past its content-length is no error then.
// Dropped at REQUEST, at a BODY, during a wait, or after one that held the
// body; a body that came whole has nothing to stop. An exchange that drops
// and answers nothing gets 500, and one its client cancels CLOSED.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@bf2d6f471fd79b9391834226e51a39e3b308cf2d";
import http.quic;
import http.tls;
import http.h3;

let ANSWER = 200000;

struct St { path: u8[..16] = "", left: i64 = 0, n: i64 = 0 }

// The events since the last look, the worker's.
var log: u8[..65536] = [];

fn begin(st: St&, out: http::Reply) {
    st.left = ANSWER;
    http::begin(out, 200, ANSWER);
    more(st, out);
}

fn more(st: St&, out: http::Reply) {
    var piece: u8[>..] = [];
    piece.resize(min(st.left, 16384), 'a');
    http::send(out, piece);
    st.left -= piece.len;
    if st.left == 0 { http::end(out); }
}

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST {
        if ev.req.target == "/log" {
            http::respond(out, 200, "text/plain", if log.len > 0 { log[..] } else { "none" });
            log.clear();
            return;
        }
        st.path.append(ev.req.target);
    }
    let p = st.path[..];
    if ev.kind == http::REQUEST {
        if ev.whole { log.append(" whole"); }
        if p == "/held" {
            http::later(out, 300);
            return;
        }
        if p == "/body" { return; }
        http::drop_input(out);
        if p == "/wait" { http::later(out, 300); }
        else if p == "/long" { http::later(out, 60000); }
        else if p != "/nothing" { begin(st, out); }
    } else if ev.kind == http::BODY {
        st.n++;
        if p == "/body" && st.n == 1 {
            http::drop_input(out);
            begin(st, out);
        } else { log.append(" BODY"); }
    } else if ev.kind == http::END { log.append(" END"); }
    else if ev.kind == http::TIMEOUT {
        http::drop_input(out);
        begin(st, out);
    } else if ev.kind == http::MORE { more(st, out); }
    else if ev.kind == http::CLOSED { format(log, " CLOSED ", ev.status); }
}

thread_fn worker(cfg: http::Config, ctx: tls::Context, epoll: bool) {
    var t = http::tls_server(ctx);
    var q = http::h3_server(St { .. });
    let e = if epoll { http::serve_epoll(cfg, St { .. }, t, q) { ev, st, out => handle(ev, st, out); } }
            else { http::serve(cfg, St { .. }, t, q) { ev, st, out => handle(ev, st, out); } };
    if e.code != 0 { http::report(e); }
    http::release(t);
}

// The client's RESET_STREAM alone, as it answers a STOP_SENDING.
fn reset(c: h3client::Client&, id: i64, size: i64) {
    var f: u8[>..] = [http::QF_RESET_STREAM];
    http::qv_put(f, id);
    http::qv_put(f, 0x10c);
    http::qv_put(f, size);
    h3client::send(c, 2, f);
}

fn sent(c: h3client::Client&, id: i64) -> i64 {
    for i in c.streams.len { if c.streams[i].id == id { return c.sent[i]; } }
    return 0;
}

fn ask(ctx: tls::Context, port: i32, path: const u8[:], what: const u8[:]) {
    // In a connection of its own, for its credit's sake.
    var c = h3client::connected(ctx, port, h3client::Hello { .. });
    c.skim = true;
    let small = what == "whole";
    h3client::request(c, 0, "POST", path, false);
    h3client::body(c, 0, 'u', if small { 100 } else { 60000 }, small);
    h3client::until(c, 3000) { h3client::over(h3client::stream(it, 0)) || h3client::stream(it, 0).stop >= 0 };
    let stop = h3client::stream(c, 0).stop;
    if what == "resets" { reset(c, 0, sent(c, 0)); }
    if what == "cancels" {
        h3client::cancel(c, 0);
        h3client::until(c, 3000) { h3client::over(h3client::stream(it, 0)) };
    }
    if what == "goes on" {
        // Two, since half the connection's window is one stream's.
        h3client::request(c, 8, "POST", path, false);
        h3client::until(c, 3000) { h3client::over(h3client::stream(it, 8)) };
        for i in 9 {
            h3client::body(c, 0, 'u', 100000, false);
            h3client::body(c, 8, 'u', 100000, false);
            h3client::take(c, 20);
        }
    }
    if what != "cancels" { h3client::until(c, 3000) { h3client::over(h3client::stream(it, 0)) }; }
    let g .= h3client::stream(c, 0);
    let len = g.len;
    let fin = g.fin;
    let code = g.reset;
    print("  ", path, ", the client ", what, ": ", if fin { "ended" } else { "not ended" }, ", whole ", len > ANSWER, ", reset ", code,
          ", STOP_SENDING ", stop);
    if what == "goes on" { print("    credit back for the rest ", c.credit > 2 << 20); }
    // The connection goes on.
    c.skim = false;
    print("   ", h3client::get(c, 4, "/log")[4..]);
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
    let port = check::ports(3);
    let names = ["serve", "serve, emulated", "serve_epoll"];
    var threads: i64[>..] = [];
    for name, i in names {
        let cfg = http::Config { address: "127.0.0.1", port: port + i as i32, tls: true, h3: true, workers: 1, mail_slots: 16,
                                 max_waiting: 16, emulate_ring: i == 1, .. };
        http::exit_on_error(http::open_listeners(cfg));
        threads.push(thread_spawn(worker, cfg, ctx, i == 2));
        print(name);
        ask(ctx, cfg.port, "/early", "resets");
        ask(ctx, cfg.port, "/early", "goes on");
        ask(ctx, cfg.port, "/long", "cancels");
        ask(ctx, cfg.port, "/early", "whole");
        ask(ctx, cfg.port, "/body", "resets");
        ask(ctx, cfg.port, "/wait", "resets");
        ask(ctx, cfg.port, "/held", "resets");
        ask(ctx, cfg.port, "/nothing", "resets");
    }
    http::stop();
    for t in threads { thread_wait(t); }
    tls::free(ctx);
}
