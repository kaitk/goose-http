// The sweep's sample of a connection's unacknowledged bytes, as both loops
// take it (http::acked_step, http::sampled), step by step: which
// connections it samples, and when write_ms restarts. A first sample, an
// empty queue, or no sample restarts nothing; falls add up to ACK_STEP; a
// rise, after a send went, is the new baseline.
import std;
import http from "../../";

struct Conn { h2: i32 = -1, state: u8 = 0 }

fn step(base: i32, q: i32) {
    let next, moved = http::acked_step(base, q);
    print("from ", base, " to ", q, ": baseline ", next, if moved { ", restarts" } else { "" });
}

fn main() {
    print("open, writing: ", http::sampled(Conn { .. }, true));
    print("open, nothing to send: ", http::sampled(Conn { .. }, false));
    print("closing after its response: ", http::sampled(Conn { state: http::CLOSING, .. }, true));
    print("draining: ", http::sampled(Conn { state: http::DRAINING, .. }, true));
    print("HTTP/1.1 chosen by ALPN: ", http::sampled(Conn { h2: -2, .. }, true));
    print("h2: ", http::sampled(Conn { h2: 0, .. }, true));
    let s = http::ACK_STEP;
    // A first sample, and a failed or forgotten one.
    step(-1, 100000);
    step(100000, -1);
    step(100000, -38);
    // Falls short of a step, then together reach it.
    step(100000, 100000 - s + 1);
    step(100000, 100000 - s);
    // An empty queue.
    step(100000, 0);
    step(0, 100000);
    // A rise, then a fall from it.
    step(50000, 90000);
    step(90000, 90000 - s);
}
