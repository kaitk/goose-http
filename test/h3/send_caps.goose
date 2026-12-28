// What a connection holds of its responses: at most H3_MAX_WINDOW
// unacknowledged, however long every packet is acknowledged, and about
// H3_QUEUE_MAX unsent over all its streams, each of which has its turn at
// the queue as it empties.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@05807d55ed493c47ff70e686040b8aac9680e09f";
import http.tls;
import http.h3;

let KIB: i64 = 1024;

// n packets of 1,200 bytes sent, and all acknowledged a round trip later.
fn round(ci: i64, n: i64, now: i64) {
    let sp .= http::h3conns[ci].sp[2];
    let first = sp.next_pn;
    for i in n {
        http::sent_add(ci, 2, http::H3Sent { conn: ci as i32, gen: 0, pn: first + i, time: now, size: 1200,
                                             eliciting: true, in_flight: true, .. });
        http::h3conns[ci].in_flight += 1200;
        http::h3conns[ci].sp[2].eliciting_in_flight++;
    }
    let sp2 .= http::h3conns[ci].sp[2];
    sp2.next_pn += n;
    sp2.largest_sent = first + n - 1;
    let all: http::QRange[1] = [http::QRange { lo: first, hi: first + n - 1 }];
    assert(http::on_ack(ci, 2, all, first + n - 1, 0, now + 40));
}

fn window(ci: i64) {
    for i in 20 { round(ci, http::h3conns[ci].cwnd / 1200, 1000 + 50 * i); }
    print("20 round trips in slow start: a window of ", http::h3conns[ci].cwnd / KIB, " KiB");
    http::h3conns[ci].ssthresh = http::h3conns[ci].cwnd / 2;
    for i in 20 { round(ci, http::h3conns[ci].cwnd / 1200, 3000 + 50 * i); }
    print("20 past it: ", http::h3conns[ci].cwnd / KIB, " KiB");
    // A share of a memory budget, an eighth of which is less.
    let cfg = http::Config { .. };
    http::blocked_share = 16384 * KIB;
    http::h3_budget(cfg);
    http::h3conns[ci].cwnd = 12000;
    http::h3conns[ci].ssthresh = 1 << 40;
    for i in 20 { round(ci, http::h3conns[ci].cwnd / 1200, 5000 + 50 * i); }
    print("with a share of 16 MiB: ", http::h3conns[ci].cwnd / KIB, " KiB");
    http::blocked_share = -1;
    http::h3_budget(cfg);
}

fn main() {
    let ci = http::h3conns.alloc_index(http::H3Conn { live: true, .. });
    window(ci);

    // Every stream a client may open, each a response that writes 64 KiB for
    // each MORE, without end.
    let cj = http::h3conns.alloc_index(http::H3Conn { live: true, .. });
    var q = http::H3ServerOf<i64> { .. };
    let cfg = http::Config { .. };
    var piece: u8[>..] = [];
    push_n(piece, 'x', 64 * KIB);
    let section: u8[8] = [0x00, 0x00, 0xd1, 0xd7, 0xc1, 0x50, 0x01, 'a'];
    for n in http::H3_STREAMS {
        var b: u8[>..] = [];
        http::qv_put(b, 0x0b);
        http::qv_put(b, 4 * n);
        http::qv_put(b, 2 + section.len);
        http::qv_put(b, 0x01);
        http::qv_put(b, section.len);
        b.append(section);
        http::h3_frames(cj, 2, b, 1000);
    }
    let none: i64 = 0;
    var most: i64 = 0;
    for turn in 200 {
        http::h3_serve_conn(q, cj, cfg, none, "", 1000 + turn) { ev, st, out =>
            if ev.kind == http::REQUEST { http::begin(out, 200, -1); }
            if ev.kind == http::MORE { st += 1; http::send(out, piece); }
        };
        most = max(most, http::h3conns[cj].queued);
        // Half of what each stream has goes out.
        let streams = http::h3conns[cj].streams;
        for k in streams {
            let t .= http::h3strms[k].tx;
            let n = (t.end - t.next + 1) / 2;
            guard n > 0 else { continue; }
            t.next += n;
            t.base = t.next;
            http::h3conns[cj].queued -= n;
            http::strm_due(cj, k);
        }
    }
    var least: i64 = 1 << 40;
    for k in http::h3conns[cj].streams { least = min(least, q.ex[k].x.state); }
    print(http::h3conns[cj].streams.len, " responses: at most ", most / (64 * KIB),
          " pieces of 64 KiB queued, and each called at least 5 times ", least >= 5);
}
