// Past its handshake, every packet restarts a connection's idle timeout, as
// RFC 9000 section 10.1 asks, so PINGs alone would keep a stalled request,
// and what it holds, forever. The connection closes with H3_NO_ERROR once no
// request stream has moved for the idle time, 30 s: new bytes of a body move it,
// bytes sent again don't, and what of a head does is h3_head_idle's. The PINGs are Handshake packets, as in
// handshake_idle, and the STREAM frames go to h3_frames as a 1-RTT packet's
// payload would.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.quic;
import http.qpack;
import http.tls;
import http.h3;

extern fn ks_set(id: i64, slot: i64, value: const u8[:]) -> bool = "tlsg_ks_set";

var client_pn: i64 = 0;

// Seals a client Handshake packet of a PING to connection ci, and hands it
// over.
fn ping(ci: i64, now: i64) {
    let c .= http::h3conns[ci];
    var p:   u8[>..]  = [0xe3, 0, 0, 0, 1];
    var cid: u8[..20] = [];
    http::h3_cid_bytes(c.cid, cid);
    p.push(cid.len as! u8);
    p.append(cid);
    p.push(c.client_scid.len as! u8);
    p.append(c.client_scid);
    let payload = "\x01\x00\x00\x00";
    p.append("\x40\x00");
    http::qv_put2_at(p, p.len - 2, 4 + payload.len + 16);
    let hdr = p.len + 4;
    for i in 4 { p.push((client_pn >> (24 - 8 * i)) as! u8); }
    p.append(payload);
    p.resize(p.len + 16, 0);
    assert(tls::quic_seal(c.t, tls::QUIC_HANDSHAKE, p, hdr, 4, client_pn));
    client_pn++;
    let h, ok = http::quic_header(p, 0, http::H3_CID_LEN);
    assert(ok);
    http::h3_packet(ci, h, p[..h.end], h.pn_at, now);
}

var q = http::H3ServerOf<bool> { .. };

// A STREAM frame of data at offset off of request stream 0, and the turn
// after it.
fn stream(ci: i64, off: i64, data: const u8[:], now: i64) {
    var f: u8[>..] = [(http::QF_STREAM | 0x06) as! u8, 0, off as! u8, data.len as! u8];
    f.append(data);
    http::h3_frames(ci, 2, f, now);
    let cfg = http::Config { .. };
    let fresh = false;
    http::h3_serve_conn(q, ci, cfg, fresh, "", now) { ev, st, out => };
}

fn accept(ctx: tls::Context) -> i64 {
    var dcid: u8[>..] = [];
    var scid: u8[>..] = [];
    for i in 8 { dcid.push((0x10 + i) as! u8); scid.push((0x20 + i) as! u8); }
    let h = http::QHeader { long: true, kind: 0, version: 1, dcid: dcid, scid: scid, token: dcid[..0], pn_at: 0, end: 0 };
    let peer = http::UdpPeer { len: 16, addr: [0; 28] };
    let ci = http::h3_accept(ctx, 0, h, peer, 0);
    assert(ci >= 0);
    let id = http::h3conns[ci].t.id;
    var secret: u8[>..] = [];
    for i in 32 { secret.push((0x31 + 5 * i) as! u8); }
    assert(tls::g_hs_begin(id, 0x1301));
    assert(ks_set(id, tls::S_SERVER_HS, secret));
    assert(tls::g_quic_keys(id, tls::QL_HANDSHAKE, tls::DIR_WRITE, tls::S_SERVER_HS));
    assert(tls::g_quic_keys(id, tls::QL_HANDSHAKE, tls::DIR_READ, tls::S_SERVER_HS));
    http::h3conns[ci].shaken = true;
    return ci;
}

fn show(ci: i64, at: i64) {
    http::h3_expire(ci, at);
    let c .= http::h3conns[ci];
    if c.state == http::H3_OPEN {
        print("  at ", at / 1000, " s: open");
    } else {
        print("  at ", at / 1000, " s: closing, ", if c.close_app { "application" } else { "transport" }, " code ",
              c.close_code);
    }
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
    http::h3max_conns = 2;

    print("PINGs at 10, 20, and 29 s, and no stream:");
    let ci = accept(ctx);
    for t in [10000, 20000, 29000] { ping(ci, t); }
    print("  idle at ", http::h3conns[ci].idle_at / 1000, " s");
    show(ci, 30000);
    http::h3_free(ci);

    // A POST's head and the start of a DATA frame of 9 bytes, then 3 of them.
    var head: u8[>..] = [];
    var fb:   u8[>..] = [];
    http::qpack_begin(fb);
    http::qpack_encode(fb, ":method", "POST");
    http::qpack_encode(fb, ":scheme", "https");
    http::qpack_encode(fb, ":path", "/");
    http::qpack_encode(fb, ":authority", "x");
    http::qv_put(head, 0x01);
    http::qv_put(head, fb.len);
    head.append(fb);
    head.append("\x00\x09");
    print("a PING at 10 s, a request body's bytes at 20 s, PINGs at 29 and 45 s, and the bytes again at 40 s:");
    let cj = accept(ctx);
    stream(cj, 0, head, 0);
    ping(cj, 10000);
    stream(cj, head.len, "abc", 20000);
    ping(cj, 29000);
    show(cj, 30000);
    stream(cj, head.len, "abc", 40000);
    ping(cj, 45000);
    print("  idle at ", http::h3conns[cj].idle_at / 1000, " s");
    show(cj, 49999);
    show(cj, 50000);
}
