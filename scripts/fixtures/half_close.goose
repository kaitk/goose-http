// Clients that shut their side after a request. /big and /mid answer whole
// responses of 4 MB and 100 KB, /plaintext a short one. /stream is an
// upgraded publisher that refills at each DRAINED, and /tick a begun response
// that sends 32 KB at each of its 2 ms TIMEOUTs: neither ends by itself.
// /held is /stream with its client's bytes held back by a wait it asks
// again at each DRAINED and TIMEOUT. Their CLOSED goes to stderr.
import std;
import os;
import http from "../../";
import hash from "github.com/kaitk/goose-hash@v0.0.8";
import http.websocket;

struct State { ws: http::WebSocket = http::WebSocket { .. }, ticking: bool = false, held: bool = false }

fn bytes(out: http::Reply, n: i64) {
    var body: u8[>..] = [];
    body.resize(n, 'x');
    http::respond(out, 200, "application/octet-stream", body);
}

fn handle(ev: http::Event, state: State&, out: http::Reply) {
    let data: u8[32768] = ['x'; 32768];
    if ev.kind == http::CLOSED {
        write_stderr(if state.ticking { "closed /tick\n" } else if state.held { "closed /held\n" } else { "closed /stream\n" });
        return;
    }
    if ev.kind == http::REQUEST {
        if ev.req.target == "/big" {
            bytes(out, 4000000);
            return;
        }
        if ev.req.target == "/mid" {
            bytes(out, 100000);
            return;
        }
        if ev.req.target == "/plaintext" {
            http::respond(out, 200, "text/plain", "Hello, World!");
            return;
        }
        if ev.req.target == "/tick" {
            state.ticking = true;
            http::begin(out, 200, -1);
            http::send(out, data);
            http::later(out, 2);
            return;
        }
        guard http::ws_upgrade(ev.req, state.ws, out) else { return; }
        state.held = ev.req.target == "/held";
    } else if ev.kind == http::TIMEOUT && state.held {
        http::later(out, 200);
        http::hold_input(out);
        return;
    } else if ev.kind == http::TIMEOUT && state.ticking {
        http::send(out, data);
        http::later(out, 2);
        return;
    } else if ev.kind != http::DRAINED {
        http::ws_read(ev, state.ws, out) { op, data, reply => };
        return;
    }
    http::ws_send(out, http::WS_BINARY, data[..8192]);
    assert(http::after_drain(out));
    if state.held {
        http::later(out, 200);
        http::hold_input(out);
    }
}

thread_fn worker(cfg: http::Config) {
    var loop_name: u8[>..] = [];
    let error = if env("LOOP", loop_name) && loop_name == "epoll" {
        http::serve_epoll(cfg, State { .. }) { ev, state, out => handle(ev, state, out); }
    } else {
        http::serve(cfg, State { .. }) { ev, state, out => handle(ev, state, out); }
    };
    http::report(error);
}

fn main() {
    http::exit_on_error(http::stop_on_signals());
    http::run(http::Config { address: "127.0.0.1", port: 27898, workers: 1, max_conns: 8, write_ms: 1000,
        body_ms: 1000, idle_ms: 1000, mail_slots: 8, max_waiting: 8, .. }, worker);
}
