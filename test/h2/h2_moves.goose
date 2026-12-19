// When output and progress restart an h2 connection's idle_ms, as the
// completion loop counts them (h2_queued, h2_moves), without a socket: on a
// connection with a stream that waits with later, and another that may hold
// DATA for its window.
import std;
import http from "../../";

struct Conn { state: u8 = http::OPEN }

reusable var streams: http::H2Stream<bool>[>..] = [];
let cfg = http::Config { .. };
let fresh = false;
let blank = http::h2_blank(fresh);
var held_bytes: u8[4] = [0; 4];
var c = Conn { .. };
var queued = 0;

// A connection whose stream 1 waits, and stream 3, which holds DATA where
// held.
fn open(held: bool) -> http::H2Conn {
    var h = http::h2_conn(cfg, 0);
    for id in [1, 3] {
        let k = streams.alloc_index(blank);
        streams[k].id = id;
        streams[k].x.stream.waiting = id == 1;
        if held && id == 3 { streams[k].out = held_bytes[..]; }
        h.streams.push(k as i32);
    }
    c.state = http::OPEN;
    queued = 0;
    return h;
}

// A turn in which the socket takes took bytes, a stream moves where moved,
// and then add bytes are queued, a response's or control frames.
fn turn(h: http::H2Conn&, what: const u8[:], took: i64, moved: bool, add: i64 = 0, response: bool = false) {
    let had = queued - took;
    queued = had + add;
    h.wrote = response;
    let first = http::h2_queued(c, h, streams, had, queued);
    print("  ", what, ": ", if http::h2_moves(h, queued, took > 0, moved || response || first) { "restarts" } else { "doesn't" });
}

fn main() {
    print("control frames, with a stream that waits");
    var h = open(false);
    turn(h, "the first", 0, false, 17);
    turn(h, "more behind it", 0, false, 17);
    turn(h, "a request taken", 0, true);
    turn(h, "all sent", 34, false);
    turn(h, "the next", 0, false, 17);
    turn(h, "all sent", 17, false);
    c.state = http::CLOSING;
    turn(h, "one more, as the connection closes", 0, false, 17);

    print("control frames, with DATA held by a window");
    h = open(true);
    turn(h, "the first", 0, false, 17);

    print("a response");
    h = open(false);
    turn(h, "a control frame before it", 0, false, 17);
    turn(h, "its first frame", 0, false, 100, true);
    turn(h, "more of it, with nothing sent", 0, false, 100, true);
    turn(h, "a control frame after it", 0, false, 17);
    turn(h, "a request taken, with nothing sent", 0, true);
    turn(h, "some sent", 117, false);
    turn(h, "the last of it sent", 100, false);
    turn(h, "a control frame behind the other", 0, false, 17);
    turn(h, "a control frame sent", 17, false);
    turn(h, "a request taken", 0, true);
}
