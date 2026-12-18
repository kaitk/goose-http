// A loop that stop ends closes its worker's share of the inotify instance
// for serve_cached, and the last loop the instance: a program that stops its
// loops and runs them again keeps no descriptor from each run. On Linux the
// process has as many descriptors open after the runs as before them; the
// output is the same everywhere. Each run
// also checks, on Linux's epoll and ring loops in turn, that the file changed
// between two requests reaches the second. Writes a file into the working
// directory, and deletes it.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@v0.0.10";
import http.client;

let NAME = "test_unwatch.tmp";

struct Download { file: http::FileBody = http::FileBody { .. } }

thread_fn worker(cfg: http::Config, epoll: bool) {
    var e = http::Error { .. };
    if epoll {
        e = http::serve_epoll(cfg, Download { .. }) { ev, st, out => answer(ev, st, out); };
    } else {
        e = http::serve(cfg, Download { .. }) { ev, st, out => answer(ev, st, out); };
    }
    if e.code != 0 { http::report(e); }
}

fn answer(ev: const http::Event&, st: Download&, out: http::Reply) {
    if ev.kind == http::REQUEST {
        let s = http::serve_cached(ev.req, out, NAME, "text/plain", 1 << 20, st.file);
        if s != 200 { http::respond(out, s, "text/plain", ""); }
    } else if ev.kind == http::MORE {
        if !http::send_file(out, st.file) { http::end(out); }
    } else if ev.kind == http::CLOSED {
        http::close_body(st.file);
    }
}

// Runs a loop on a thread of its own, has it serve the file once, and stops
// it.
fn run(port: i32, epoll: bool) {
    let w = thread_spawn(worker, http::Config { address: "127.0.0.1", port: port, workers: 1, .. }, epoll);
    var up = false;
    for i in 500 {
        var s, e = http::connect("127.0.0.1", port, 1000);
        if e.code == 0 {
            http::hangup(s);
            up = true;
            break;
        }
        sleep_ms(10);
    }
    assert(up);
    var session = http::session(5000);
    let r, e = http::get(session, str("http://127.0.0.1:", port, "/"));
    assert(e.code == 0 && r.status == 200 && r.body == "12345");
    // A change before the next request reaches its response through the
    // loop's pass.
    assert(write_file(NAME, "123456"));
    let r2, e2 = http::get(session, str("http://127.0.0.1:", port, "/"));
    assert(e2.code == 0 && r2.status == 200 && r2.body == "123456");
    assert(write_file(NAME, "12345"));
    http::free(session);
    http::stop();
    thread_wait(w);
}

// How many descriptors the process has open.
fn open_fds() -> i64 {
    var names: u8[>..] = [];
    assert(list_dir("/proc/self/fd", names));
    var n: i64 = 0;
    for c in names { if c == '\n' { n += 1; } }
    return n;
}

fn main() {
    // A port of its own, as the runner runs each build of a test at once, below
    // the ephemeral ports (32768 up), where another test's client blocks the bind.
    let port = 20000 + (random_seed() % 9000) as i32;
    let linux = file_exists("/proc/version");
    assert(write_file(NAME, "12345"));
    // The first run opens what the process keeps from then on.
    run(port, false);
    let before = if linux { open_fds() } else { 0 };
    for i in 4 { run(port, linux && i % 2 == 1); }
    let after = if linux { open_fds() } else { 0 };
    print("no descriptor left open: ", after == before);
    assert(delete_file(NAME));
}
