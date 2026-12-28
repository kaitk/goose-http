// What an upload counts for its connection's pace (h3_paced), by which a
// memory budget tells a stalled client: the request bytes that newly came,
// wherever they fill in. One byte far ahead is one byte, though the room up to
// it is held, and bytes sent again, or for a stream that's stopped, are none.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@05807d55ed493c47ff70e686040b8aac9680e09f";
import http.quic;
import http.tls;
import http.h3;

var now: i64 = 1000;

// n bytes at off on stream id come a second later: whether the pace starts
// again.
fn put(ci: i64, id: i64, off: i64, n: i64) -> bool {
    var f: u8[>..] = [];
    http::quic_write_stream_head(f, id, off, n, false);
    f.resize(f.len + n, 'x');
    now += 1000;
    let eliciting, taken = http::h3_frames(ci, 2, f, now);
    assert(eliciting && taken && http::h3conns[ci].state == http::H3_OPEN);
    return http::h3conns[ci].paced_at == now;
}

// Whether the pace starts again as the bytes from..to come, a thousand at a
// time.
fn fill(ci: i64, id: i64, from: i64, to: i64) -> bool {
    var again = false;
    var at = from;
    while at < to {
        if put(ci, id, at, 1000) { again = true; }
        at += 1000;
    }
    return again;
}

fn main() {
    let ci = http::h3conns.alloc_index(http::H3Conn { live: true, state: http::H3_OPEN, shaken: true, .. });
    print("in order, 20 KB: ", fill(ci, 0, 0, 20000));
    http::h3conns[ci].paced = 0;
    print("one byte 60 KB ahead: ", put(ci, 4, 60000, 1));
    print("  on the first stream too: ", put(ci, 0, 60000, 1));
    print("  the gap filled: ", fill(ci, 4, 0, 20000));
    http::h3conns[ci].paced = 0;
    print("the same bytes again: ", fill(ci, 4, 0, 20000));
    print("what's held counts whole: ", http::h3_outstanding(http::h3conns[ci]) == 120002);
    let k = http::strm_find(http::h3conns[ci], 0);
    http::h3_stop_rx(k, http::H3_NO_ERROR);
    print("a stopped stream's rest: ", fill(ci, 0, 40000, 60000), ", ", put(ci, 0, 90000, 1));
}
