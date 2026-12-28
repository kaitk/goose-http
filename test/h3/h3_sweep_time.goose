// The time h3_sweep counts against a response its client holds, sweep by
// sweep. It starts at the sweep that first finds the response held, so not
// while the response, none of it sent, waits for the congestion window; and a
// packet that ends an outage adds one sweep's time, not the outage's.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@bf2d6f471fd79b9391834226e51a39e3b308cf2d";
import http.tls;
import http.h3;

fn main() {
    var q = http::h3_server();
    let cfg = http::Config { write_ms: 60000, .. };
    let ci = http::h3conns.alloc_index(http::H3Conn { live: true, shaken: true, state: http::H3_OPEN, tx_max: 1 << 20, .. });
    let k = http::strm_alloc(ci, 0, http::K_REQUEST);
    let c .= http::h3conns[ci];
    let st .= http::h3strms[k];
    st.tx.max = 1 << 20;
    st.tx.end = 1000;

    // The stream's time after a sweep at now, the connection having moved at
    // moved.
    fn sweep(now: i64, moved: i64) -> i64 {
        c.moved_at = moved;
        http::h3_sweep(q, cfg, now) { ev, st, out => };
        return st.stalled;
    }
    print("none sent: ", sweep(1000, 1000), " ", sweep(2000, 2000), " ", sweep(3000, 3000));
    st.tx.next = 1000;
    print("sent just before a sweep: ", sweep(4000, 4000), " ", sweep(5000, 5000));
    print("an outage: ", sweep(6000, 5000), " ", sweep(7000, 5000), " ", sweep(15000, 5000), " ", sweep(16000, 5000));
    print("one packet: ", sweep(17000, 16999), " ", sweep(18000, 16999));
    st.tx.next = 500;
    st.tx.max = 500;
    print("held by its window, with nothing moving: ", sweep(19000, 16999), " ", sweep(20000, 16999));
}
