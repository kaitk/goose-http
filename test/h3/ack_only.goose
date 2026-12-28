// An ACK whose largest packet number is an ACK-only packet's, of which the
// server keeps no record: the packets before it are lost as before any other
// (RFC 9002, section 6.1), at once by their number or after a time, and
// leave the list, so that later ACKs don't pass them again.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@bf2d6f471fd79b9391834226e51a39e3b308cf2d";
import http.tls;
import http.h3;

fn listed(ci: i64) -> i64 {
    var n = 0;
    var k = http::h3conns[ci].sp[2].head;
    while k >= 0 {
        n++;
        k = http::h3sent[k].next;
    }
    return n;
}

fn main() {
    let ci = http::h3conns.alloc_index(http::H3Conn { live: true, state: http::H3_OPEN, shaken: true, .. });
    for pn in 1000 {
        http::sent_add(ci, 2, http::H3Sent {
            conn: ci as i32, gen: 0, pn: pn, time: 1000, size: 1200, eliciting: true, in_flight: true, ..
        });
    }
    let c .= http::h3conns[ci];
    c.in_flight = 1000 * 1200;
    c.sp[2].eliciting_in_flight = 1000;
    c.sp[2].largest_sent = 1000;
    fn ack(now: i64) -> bool { http::on_ack(ci, 2, [http::QRange { lo: 1000, hi: 1000 }], 1000, 0, now) }
    assert(ack(1010));
    print("1,000 packets, then an ACK-only one acknowledged: listed ", listed(ci), ", in flight ", c.in_flight / 1200,
          ", a time for the rest ", c.sp[2].loss_time > 1010);
    assert(ack(1010));
    print("again: listed ", listed(ci));
    http::detect_lost(ci, 2, c.sp[2].loss_time);
    print("at that time: listed ", listed(ci), ", in flight ", c.in_flight / 1200);
}
