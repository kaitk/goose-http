// What streams receive, against a model that keeps a flag for each byte: 60,000
// random steps on four streams at a time, whose bytes share one pool. A step
// sends a frame, at any offset, overlapping or past a gap, with the stream's
// end at times or past a limit; takes some of what's ready; resets the
// stream; or stops it from this side. After each, the answer, the bytes ready,
// the ranges noted, and the connection's count of bytes agree. The seed is
// fixed.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;
import http.h3;

let SIZE = 4096;
let STEPS = 60000;

struct Model {
    id:      i64,
    have:    bool[SIZE] = [false; SIZE],
    read:    i64        = 0,
    upto:    i64        = 0,
    high:    i64        = 0,
    fin:     i64        = -1,
    stopped: bool       = false,
    // How long it will be, and the most a frame of it has.
    len:   i64,
    piece: i64,
    // Only every other byte comes, until this many frames were refused.
    sparse: i64,
}

fn byte(id: i64, i: i64) -> u8 { ((id * 31 + i * 7 + i / 250) % 256) as! u8 }

// The ranges past the first gap, and whether r notes the same.
fn ranges(m: const Model&, r: const http::H3Rx&) -> i64, bool {
    var n = 0;
    var same = true;
    var i = m.upto;
    while i < m.high && i < SIZE {
        if !m.have[i] {
            i++;
            continue;
        }
        let lo = i;
        while i < SIZE && m.have[i] { i++; }
        if n >= r.apart.n { same = false; }
        else {
            let g = http::h3apart[r.apart.at + n];
            if g.lo != lo || g.hi != i { same = false; }
        }
        n++;
    }
    return n, same && n == r.apart.n;
}

fn main() {
    var g = rng { 42 };
    fn below(n: i64) -> i64 { (rand_u64(g) % n as! u64) as! i64 }
    fn fresh(id: i64) -> Model {
        let small = below(3) == 0;
        return Model { id: id, len: below(SIZE - 1) + 1, piece: if small { 2 } else { 600 }, sparse: if id % 20 == 0 { 60 } else { 0 }, .. };
    }

    let ci = http::h3conns.alloc_index(http::H3Conn { live: true, bidi_max: 1 << 40, .. });
    var ms: Model[4] = [Model { id: 0, len: 1, piece: 1, sparse: 0, .. }; 4];
    var next = 0;
    for &m in ms {
        m = fresh(next * 4);
        next++;
    }
    var total = 0;
    var read = 0;
    var refused = 0;
    var errors = 0;
    var ended = 0;
    var resets = 0;
    var stops = 0;
    var most = 0;
    var buf: u8[>..] = [];
    for step in STEPS {
        let m .= ms[below(4)];
        var k = http::strm_find(http::h3conns[ci], m.id);
        let op = if m.sparse > 0 { 0 } else { below(1000) };
        if k < 0 || op < 800 {
            // A frame: of what's missing mostly, near where the stream is.
            var off = below(m.len + 1);
            if below(8) == 0 { off = m.upto; }
            var n = min(below(m.piece) + 1, m.len - off);
            var fin = off + n == m.len && below(2) == 0;
            if below(200) == 0 { fin = !fin; }
            if below(200) == 0 { off = m.len; n = min(3, SIZE - off); }
            if below(500) == 0 { off = m.read + (1 << 20) + 5000; n = 1; }
            if m.sparse > 0 {
                off = 2 * below(SIZE / 2 - 1) + 1;
                n = 1;
                fin = false;
            }
            let end = off + n;
            buf.clear();
            for i in off..end { buf.push(byte(m.id, i)); }
            var want = 0;
            let limit = if k < 0 { http::H3_FIRST_STREAM_WINDOW } else { http::h3strms[k].rx.max };
            let lo = clamp(off, m.read, max(end, m.read));
            if m.fin >= 0 && (end > m.fin || (fin && end != m.fin)) || (fin && end < m.high) { want = http::QE_FINAL_SIZE_ERROR; }
            else if end > limit { want = http::QE_FLOW_CONTROL_ERROR; }
            else if !m.stopped && lo < end && lo > m.upto && k >= 0 {
                let have, _ = ranges(m, http::h3strms[k].rx);
                var touches = m.have[lo - 1] || (end < SIZE && m.have[end]);
                for i in lo..end { if m.have[i] { touches = true; } }
                if have == http::H3_APART && !touches { want = http::H3_NO_ROOM; }
            }
            // The bytes it says arrived are those that hadn't.
            var new = 0;
            if want == 0 && !m.stopped { for i in lo..end { if !m.have[i] { new++; } } }
            var arrived: i64 = 0;
            var moves = false;
            let e = http::h3_stream_in(ci, m.id, off, buf, fin, arrived, moves);
            assert(e == want && arrived == new);
            if want == http::H3_NO_ROOM {
                refused++;
                if m.sparse > 0 { m.sparse--; }
            }
            if want > 0 { errors++; }
            if want == 0 {
                if fin { m.fin = end; }
                total += max(end - m.high, 0);
                m.high = max(m.high, end);
                if m.stopped {
                    read += m.high - m.read;
                    m.read = m.high;
                    m.upto = m.high;
                } else {
                    for i in off..end { m.have[i] = true; }
                    while m.upto < SIZE && m.have[m.upto] { m.upto++; }
                }
                // Past its length, it's of that length now.
                m.len = max(m.len, m.high);
            }
            k = http::strm_find(http::h3conns[ci], m.id);
        } else if op < 985 {
            let st .= http::h3strms[k];
            let n = if m.stopped { 0 } else { below(m.upto - m.read + 1) };
            http::rx_take(st.rx, n);
            http::h3_consumed(ci, k, n);
            m.read += n;
            read += n;
        } else if op < 995 {
            // A reset, whose size may be far past what came.
            let final = if m.fin >= 0 { m.fin } else { m.high + below(3) * below(500000) };
            assert(http::h3_reset_in(ci, m.id, final) == 0);
            total += final - m.high;
            read += final - m.read;
            m.high = final;
            m.fin = final;
            m.read = final;
            m.upto = final;
            m.stopped = true;
            resets++;
        } else {
            http::h3_stop_rx(k, http::H3_NO_ERROR);
            read += m.high - m.read;
            m.read = m.high;
            m.upto = m.high;
            m.stopped = true;
            stops++;
        }
        let c .= http::h3conns[ci];
        let r .= http::h3strms[k].rx;
        let bytes = http::rx_ready(r);
        assert(r.read == m.read && r.upto == m.upto && r.high == m.high && r.fin == m.fin && bytes.len == m.upto - m.read);
        for b, i in bytes { assert(b == byte(m.id, m.read + i)); }
        assert(r.start <= r.read && r.upto <= r.start + r.data.cap && r.data.cap <= r.max);
        assert(c.rx_total == total && c.rx_read == read);
        if !m.stopped {
            let n, same = ranges(m, r);
            assert(same);
            most = max(most, n);
        }
        // Read to its end, or reset, or stopped long enough: another.
        let over = m.fin >= 0 && m.read == m.fin || (m.stopped && below(20) == 0);
        if over {
            http::strm_close(ci, k);
            m = fresh(next * 4);
            next++;
            ended++;
        }
        // The connection's window goes on: credit for what was skipped.
        assert(c.rx_max - c.rx_read >= 1 << 20);
    }
    print(STEPS, " steps, ", ended, " streams, as the model has them");
    print("  covered: errors ", errors > 100, ", refused for its gap ", refused > 100, ", resets ", resets > 100, ", stops ",
          stops > 50, ", ranges at most ", most);
    for m in ms {
        let k = http::strm_find(http::h3conns[ci], m.id);
        if k >= 0 { http::strm_close(ci, k); }
    }
}
