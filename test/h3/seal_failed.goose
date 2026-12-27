// A datagram whose packet doesn't seal isn't sent, since its bytes would go
// out as written: here a path MTU probe on a connection with no 1-RTT keys.
// It still counts as sent, so loss detection finds it lost.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@e89c1f045a4a7cef28fa9042dd45fb72b2cddda1";
import http.quic;
import http.tls;
import http.h3;

fn main() {
    var chain: u8[>..] = [];
    var key:   u8[>..] = [];
    let failed = tls::run() {
        let k = tls::key_generate(tls::P256);
        chain = tls::self_signed(k, ["localhost"], 1);
        key = tls::key_pem(k);
        tls::free(k);
    };
    assert(failed.len == 0);
    let ctx, made = tls::server(chain, key, ["h3"]);
    assert(made);
    var dcid: u8[>..] = [];
    var scid: u8[>..] = [];
    for i in 8 { dcid.push((0x10 + i) as! u8); scid.push((0x20 + i) as! u8); }
    let h = http::QHeader { long: true, kind: 0, version: 1, dcid: dcid, scid: scid, token: dcid[..0], pn_at: 0, end: 0 };
    let peer = http::UdpPeer { len: 16, addr: [0; 28] };
    http::h3max_conns = 1;
    http::h3fds.push(-1);
    let ci = http::h3_accept(ctx, 0, h, peer, 0);
    assert(ci >= 0);
    http::h3conns[ci].shaken = true;
    var tx: u8[>..] = [];
    http::h3_probe_out(tx, ci, 0);
    let c .= http::h3conns[ci];
    print("a probe without 1-RTT keys: ", c.tx_bytes, " bytes sent, probing ", c.probing, ", ", c.in_flight,
          " bytes in flight");
}
