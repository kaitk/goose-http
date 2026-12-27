// The room a client may claim of a worker's memory follows what it has sent.
// Single bytes far ahead on every stream hold the first windows at most; a
// body taken as it comes widens its stream's window and the connection's to
// their most; and requests reset with bytes they never sent get their credit
// back, so that the connection doesn't stall, but widen nothing.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@e89c1f045a4a7cef28fa9042dd45fb72b2cddda1";
import http.tls;
import http.h3;

fn connection() -> i64 { return http::h3conns.alloc_index(http::H3Conn { live: true, .. }); }

// What the streams of connection ci hold for bytes received.
fn held(ci: i64) -> i64 {
    var n = 0;
    for k in http::h3conns[ci].streams { n += http::h3strms[k].rx.data.cap; }
    return n;
}

fn main() {
    var ci = connection();
    var taken = 0;
    for j in 16 {
        let k = http::strm_find(http::h3conns[ci], 4 * j);
        assert(k < 0);
        if http::h3_stream_in(ci, 4 * j, http::H3_FIRST_STREAM_WINDOW - 1, "x", false) == 0 { taken++; }
    }
    print("a byte at the end of each stream's window: ", taken, " streams taken, ", held(ci), " bytes held");

    ci = connection();
    var piece: u8[>..] = [];
    push_n(piece, 'x', 1000);
    var off = 0;
    while off < 12000000 {
        assert(http::h3_stream_in(ci, 0, off, piece, false) == 0);
        off += piece.len;
        let k = http::strm_find(http::h3conns[ci], 0);
        http::rx_take(http::h3strms[k].rx, piece.len);
        http::h3_consumed(ci, k, piece.len);
        if off == 100000 || off == 1000000 || off == 12000000 {
            print("after ", off, " bytes taken: ", http::h3strms[k].rx.max - off, " more on the stream, ",
                  http::h3conns[ci].rx_max - off, " on the connection, ", held(ci), " bytes held");
        }
    }

    ci = connection();
    for j in 100 {
        assert(http::h3_stream_in(ci, 4 * j, 0, "x", false) == 0);
        assert(http::h3_reset_in(ci, 4 * j, 0, http::H3_FIRST_STREAM_WINDOW) == 0);
        http::strm_close(ci, http::strm_find(http::h3conns[ci], 4 * j));
    }
    let c .= http::h3conns[ci];
    print("after 100 requests of a window each, reset: ", c.rx_max - c.rx_total >= http::H3_FIRST_CONN_WINDOW / 2,
          " that half a first window is left, at most ", c.rx_max - c.rx_total <= http::H3_FIRST_CONN_WINDOW, " that one is");
}
