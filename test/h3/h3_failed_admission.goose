// A datagram whose first packet fails authentication after h3_accept admitted
// it must not leave a live slot with no timer: the datagram loop releases a
// connection it accepted itself when the first packet never entered the
// managed lifecycle (no touch), and keeps established-connection semantics
// otherwise. Before that, each failing datagram leaked a slot with no expiry —
// the audit's PoC retained ~16 KB per datagram, unchanged past the idle
// constant. Covers: a flood of failing datagrams against a cap of 2 returns
// the open count to baseline and keeps the capacity reusable, the lookup
// entries go with the slot, a direct accept still succeeds after the flood,
// and a failing packet against an established connection leaves it live.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.quic;
import http.tls;
import http.h3;

// A 1,200-byte datagram: one Initial packet to dcid, empty token, zero Length
// (two-byte varint), then padding. The zero-Length packet fails header
// unprotect, so h3_packet returns without a touch. The audit's PoC shape.
fn failing(dcid: const u8[:]) -> u8[>..] {
    var d: u8[>..] = [0xc3, 0, 0, 0, 1];
    d.push(dcid.len as! u8);
    d.append(dcid);
    d.push(8);
    for i in 8 { d.push((0x20 + i) as! u8); }
    d.push(0);
    d.push(0x40);
    d.push(0);
    d.resize(1200, 0x5a);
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
    let peer = http::UdpPeer { len: 16, addr: [0; 28] };
    http::h3max_conns = 2;
    var tx: u8[>..] = [];
    print("open at start: ", http::h3open);
    for i in 5 {
        var dcid: u8[>..] = [];
        for j in 8 { dcid.push((0x30 + i * 8 + j) as! u8); }
        var d = failing(dcid);
        http::h3_datagram(tx, srv, q, 0, d, peer, 0) { ev, st, out => };
        print("failing datagram ", i, ": open ", http::h3open, ", lookup ", http::h3_lookup(dcid, true));
    }
    // Capacity is reusable: a direct accept still succeeds after the flood.
    var dcid: u8[>..] = [];
    var scid: u8[>..] = [];
    for j in 8 { dcid.push((0x60 + j) as! u8); scid.push((0x20 + j) as! u8); }
    let h = http::QHeader { long: true, kind: 0, version: 1, dcid: dcid, scid: scid, token: dcid[..0], pn_at: 0, end: 0 };
    let ci = http::h3_accept(ctx, 0, h, peer, 0);
    print("accept after the flood: ", ci >= 0, ", open ", http::h3open);
    if ci >= 0 {
        // A failing packet against an established connection keeps its
        // semantics: the connection stays live and is not released.
        var d = failing(dcid);
        http::h3_datagram(tx, srv, q, 0, d, peer, 0) { ev, st, out => };
        print("established after a failing packet: live ", http::h3conns[ci].live, ", open ", http::h3open);
        http::h3_free(ci);
    }
    print("open at end: ", http::h3open);
}
