// How many waits that are due at once a pass of each loop ends: 64 on serve, so
// that it reads what clients sent between one pass's answers and the next's, and
// all of them on serve_epoll. WAITS fall due while another request keeps the
// worker. The first to end wakes one more, and a loop delivers that after the
// pass's timeouts, so those before it are one pass's.
import std;
import http from "../../";
import check from "../";

let WAITS = 65;
// Long enough to open them all on a busy machine before the first is due.
let WAIT_MS = 1000;

struct St { long: bool = false }

// The worker's waits begun, when the last is due, those ended, and how many had
// when the long one woke.
var begun = 0;
var due: i64 = 0;
var ended = 0;
var at_wake = -1;
var long = http::MailAddress { .. };

fn handle(ev: http::Event, st: St&, out: http::Reply) {
    if ev.kind == http::REQUEST {
        let t = ev.req.target;
        if t == "/wait" {
            http::later(out, WAIT_MS);
            begun++;
            due = http::net_clock_ms() + WAIT_MS;
        } else if t == "/long" {
            st.long = true;
            long = http::later(out, 60000);
            begun++;
        } else if t == "/nap" {
            // Past when the last is due.
            sleep_ms(max(due - http::net_clock_ms(), 0) + 20);
            http::respond(out, 200, "text/plain", str(ended, " ended before it"));
        } else { http::respond(out, 200, "text/plain", str(begun)); }
    } else if ev.kind == http::TIMEOUT {
        if ended == 0 { http::wake(long, 1); }
        ended++;
        http::respond(out, 200, "text/plain", "");
    } else if ev.kind == http::WAKE && st.long {
        at_wake = ended;
        http::respond(out, 200, "text/plain", str(at_wake));
    }
}

thread_fn worker(cfg: http::Config, kind: i64) {
    var own = cfg;
    own.emulate_ring = kind == 2;
    let e = if kind == 0 { http::serve_epoll(own, St { .. }) { ev, st, out => handle(ev, st, out); } }
            else { http::serve(own, St { .. }) { ev, st, out => handle(ev, st, out); } };
    http::exit_on_error(e);
}

fn dial(port: i32) -> http::Socket {
    for i in 500 {
        let s, e = http::connect("127.0.0.1", port, 5000);
        if e.code == 0 { return s; }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
}

fn ask(s: http::Socket, path: const u8[:]) {
    assert(http::send_all(s, str("GET ", path, " HTTP/1.1\r\nHost: x\r\n\r\n"), 1000).code == 0);
}

fn answer(s: http::Socket) -> u8[>..] {
    var buf: u8[4096] = [0; 4096];
    let n = http::recv(s, buf, 10000);
    assert(n > 0);
    return str(buf[find(buf[..n], "\r\n\r\n") + 4..n]);
}

fn main() {
    let kinds = check::loops();
    let port = check::ports(kinds.len as i32);
    var ids: i64[>..] = [];
    for kind, k: i32 in kinds {
        let at = port + k;
        ids.push(thread_spawn(worker, http::Config { address: "127.0.0.1", port: at, workers: 1, mail_slots: 256, max_waiting: 256, .. }, kind));
        // Every connection first, as one can take a second when its packet is lost.
        var all: http::Socket[>..] = [];
        for i in WAITS + 1 { all.push(dial(at)); }
        var nap = dial(at);
        for &s, i in all { ask(s, if i == 0 { "/long" } else { "/wait" }); }
        // The nap begins once every wait has, and before the first is due.
        var have: u8[>..] = [];
        for i in 5000 {
            ask(nap, "/");
            have = answer(nap);
            guard have != str(WAITS + 1) else { break; }
            sleep_ms(1);
        }
        assert(have == str(WAITS + 1));
        ask(nap, "/nap");
        let early = answer(nap);
        print(["serve_epoll", "serve", "serve, emulated"][kind]);
        print("  ", WAITS, " waits due at once, ", early, ": one pass ends ", answer(all[0]));
        for &s, i in all {
            if i > 0 { answer(s); }
            http::hangup(s);
        }
        http::hangup(nap);
    }
    http::stop();
    for id in ids { thread_wait(id); }
}
