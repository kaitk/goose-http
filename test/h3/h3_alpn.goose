// A connection whose handshake chose an ALPN protocol other than h3 closes
// with no_application_protocol, CRYPTO_ERROR 0x178 (RFC 9001, section 8.1):
// one context can list h2 and h3, for TCP and UDP listeners both. The
// ClientHello is RFC 9001's (A.2), which offers only "alpn".
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@bf2d6f471fd79b9391834226e51a39e3b308cf2d";
import http.quic;
import http.tls;
import http.h3;

// Its CRYPTO frame: type, offset 0, length 241, and the ClientHello.
let CLIENT_CRYPTO = """
    06 00 40 f1 01 00 00 ed 03 03 eb f8 fa 56 f1 29 39 b9 58 4a 38 96 47 2e c4 0b b8 63 cf d3 e8 68
    04 fe 3a 47 f0 6a 2b 69 48 4c 00 00 04 13 01 13 02 01 00 00 c0 00 00 00 10 00 0e 00 00 0b 65 78
    61 6d 70 6c 65 2e 63 6f 6d ff 01 00 01 00 00 0a 00 08 00 06 00 1d 00 17 00 18 00 10 00 07 00 05
    04 61 6c 70 6e 00 05 00 05 01 00 00 00 00 00 33 00 26 00 24 00 1d 00 20 93 70 b2 c9 ca a4 7f ba
    ba f4 55 9f ed ba 75 3d e1 71 fa 71 f5 0f 1c e1 5d 43 e9 94 ec 74 d7 48 00 2b 00 03 02 03 04 00
    0d 00 10 00 0e 04 03 05 03 06 03 02 03 08 04 08 05 08 06 00 2d 00 02 01 01 00 1c 00 02 40 01 00
    39 00 32 04 08 ff ff ff ff ff ff ff ff 05 04 80 00 ff ff 07 04 80 00 ff ff 08 01 10 01 04 80 00
    75 30 09 01 10 0f 08 83 94 c8 f0 3e 51 57 08 06 04 80 00 ff ff
    """;

fn unhex(s: const u8[:]) -> u8[>..] {
    var out:    u8[>..] = [];
    var digits: u8[>..] = [];
    for c in s {
        if c != ' ' && c != '\n' { digits.push(c); }
    }
    for i in digits.len / 2 {
        let v, ok = parse_int(digits[2 * i..2 * i + 2], 16);
        assert(ok);
        out.push(v as! u8);
    }
    return out;
}

fn hex(v: i64) -> u8[>..] {
    var out: u8[>..] = [];
    format_int(out, v, 16, 0, '0');
    return out;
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
    let ctx, made = tls::server(chain, key, ["alpn", "h3"]);
    assert(made);
    let dcid = unhex("83 94 c8 f0 3e 51 57 08");
    let h = http::QHeader { long: true, kind: 0, version: 1, dcid: dcid, scid: dcid, token: dcid[..0], pn_at: 0, end: 0 };
    let peer = http::UdpPeer { len: 16, addr: [0; 28] };
    http::h3max_conns = 1;
    let ci = http::h3_accept(ctx, 0, h, peer, 0);
    assert(ci >= 0);
    http::h3_frames(ci, 0, unhex(CLIENT_CRYPTO), 0);
    let c .= http::h3conns[ci];
    print("ALPN ", tls::alpn(c.t), ": open ", c.state == http::H3_OPEN, ", close code 0x", hex(c.close_code));
}
