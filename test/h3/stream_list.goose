// A connection's list of open streams loses each stream that closes, in any
// order, and keeps the rest findable by their IDs. A client opens 100 request
// streams, the last first, which opens those below it, and three of its
// unidirectional streams; then they close in a scrambled order. A stream ID
// at or past the client's next isn't open, and an ID closed stays closed.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@b55ecfd414ff4fc7a75abab62f3ddce43b6ab232";
import http.tls;
import http.h3;

// Whether the connection's list holds just the streams open[i] marks, each
// at its place, found by its ID.
fn consistent(ci: i64, open: const bool[:]) -> bool {
    let c .= http::h3conns[ci];
    var n = 0;
    for j in open.len {
        let id = j * 4;
        let k = http::strm_find(c, id);
        if open[j] {
            guard k >= 0 && http::h3strms[k].id == id && c.streams[http::h3strms[k].at] == k as i32 else { return false; }
            n++;
        } else {
            guard k < 0 else { return false; }
        }
    }
    for i in c.streams.len {
        guard http::h3strms[c.streams[i]].at == i as i32 else { return false; }
    }
    return c.streams.len == n + 3;
}

fn main() {
    let ci = http::h3conns.alloc_index(http::H3Conn { live: true, .. });
    assert(http::h3_stream_in(ci, 99 * 4, 0, "x", false) == 0);
    for u in 3 { assert(http::h3_stream_in(ci, u * 4 + 2, 0, "", false) == 0); }
    let c .= http::h3conns[ci];
    print("opened: ", c.streams.len, " streams, next request ", c.bidi_next, ", next unidirectional ", c.uni_next);
    print("request 100 found before it opens: ", http::strm_find(c, 100 * 4) >= 0);
    print("unidirectional 3 found before it opens: ", http::strm_find(c, 3 * 4 + 2) >= 0);
    var open: bool[>..] = [];
    for j in 100 { open.push(true); }
    assert(consistent(ci, open));
    var order: i64[>..] = [];
    for j in 100 { order.push(j); }
    var seed: u64 = 12345;
    for i in 99 {
        seed = seed ^ (seed << 13);
        seed = seed ^ (seed >> 7);
        seed = seed ^ (seed << 17);
        let j = 99 - i;
        let o = (seed % ((j + 1) as u64)) as i64;
        let t = order[j];
        order[j] = order[o];
        order[o] = t;
    }
    var ok = true;
    for j in order {
        http::strm_close(ci, http::strm_find(http::h3conns[ci], j * 4));
        open[j] = false;
        if !consistent(ci, open) { ok = false; }
    }
    let c2 .= http::h3conns[ci];
    print("100 closed out of order: consistent after each ", ok, ", left ", c2.streams.len, ", closed ", c2.bidi_closed);
    assert(http::h3_stream_in(ci, 7 * 4, 0, "late", false) == 0);
    print("a closed request's late bytes dropped: ", http::strm_find(http::h3conns[ci], 7 * 4) < 0);
}
