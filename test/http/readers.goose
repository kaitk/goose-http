// How fast a client reads a large response, at once: slow_readers's that read
// slowly, and paused_readers's whose handlers pause. One stop ends both.
// Windows lacks serve_epoll.
import std;
import http from "../../";
import check from "../";
import http.shared;
import http.hpack;
import http.h2frame;
import parts.slow_readers;
import parts.paused_readers;

fn main() {
    let a = thread_spawn(slow_readers::run, 0);
    let b = thread_spawn(paused_readers::run, 1);
    check::print_said(["slow_readers", "paused_readers"]);
    http::stop();
    thread_wait(a);
    thread_wait(b);
}
