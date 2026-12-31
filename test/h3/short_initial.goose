// An Initial packet in a datagram under 1,200 bytes is discarded (RFC 9000,
// section 14.1), for a connection that exists as for a new one: it counts
// nothing toward the anti-amplification limit. One of 1,200 bytes counts.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.quic;
import http.tls;
import http.h3;

// A datagram of size bytes: one Initial packet to dcid, its payload filler.
fn initial(dcid: const u8[:], size: i64) -> u8[>..] {
    var d: u8[>..] = [0xc3, 0, 0, 0, 1];
    d.push(dcid.len as! u8);
    d.append(dcid);
    d.push(8);
    for i in 8 { d.push((0x20 + i) as! u8); }
    d.push(0);
    d.append("\x40\x00");
    http::qv_put2_at(d, d.len - 2, size - d.len);
    d.resize(size, 0x5a);
    return d;
}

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
    var srv = http::tls_server(ctx);
    var q = http::h3_server();
    var dcid: u8[>..] = [];
    var scid: u8[>..] = [];
    for i in 8 { dcid.push((0x10 + i) as! u8); scid.push((0x20 + i) as! u8); }
    let h = http::QHeader { long: true, kind: 0, version: 1, dcid: dcid, scid: scid, token: dcid[..0], pn_at: 0, end: 0 };
    let peer = http::UdpPeer { len: 16, addr: [0; 28] };
    http::h3max_conns = 1;
    let ci = http::h3_accept(ctx, 0, h, peer, 0);
    assert(ci >= 0);
    var tx: u8[>..] = [];
    var short = initial(dcid, 600);
    http::h3_datagram(tx, srv, q, 0, short, peer, 0) { ev, st, out => };
    print("an Initial in 600 bytes: ", http::h3conns[ci].rx_bytes, " bytes counted");
    var full = initial(dcid, 1200);
    http::h3_datagram(tx, srv, q, 0, full, peer, 0) { ev, st, out => };
    print("an Initial in 1,200 bytes: ", http::h3conns[ci].rx_bytes, " bytes counted");
}
