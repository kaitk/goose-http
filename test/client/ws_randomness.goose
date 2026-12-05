// Supply known entropy and an explicit failure in this program's namespace.
// The separate ws_client fixture exercises the real OS source over ws/wss.
import std;
import http from "../../";
import hash from "github.com/kaitk/goose-hash@v0.0.4";
import tls from "github.com/kaitk/goose-tls@v0.0.6";
import http.wsclient;

var fail_entropy = false;
var entropy_calls = 0;

fn http::random_bytes(out: u8[:]) -> bool {
    entropy_calls++;
    if fail_entropy { return false; }
    for i in out.len { out[i] = (entropy_calls * 17 + i) as! u8; }
    return true;
}

fn connected_pair() -> http::WsClient, i32 {
    let a, ok = http::address("127.0.0.1");
    assert(ok);
    let lfd = http::net_listen(a.ip, 0, 4, 0);
    assert(lfd >= 0);
    let s, e = http::connect("127.0.0.1", http::net_port(lfd), 1000);
    assert(e.code == 0);
    let peer = http::net_accept(lfd, 0);
    http::net_close(lfd);
    assert(peer >= 0);
    return http::WsClient { session: http::Session { s: s, .. }, phase: http::WscLife.Open, .. }, peer;
}

fn receive(peer: i32, out: u8[:]) {
    var at = 0;
    while at < out.len {
        let n = http::net_recv(peer, out[at..]);
        assert(n > 0);
        at += n;
    }
}

fn failed_frame(kind: i64) {
    var w, peer = connected_pair();
    fail_entropy = true;
    let e = if kind == 0 { http::ws_client_text(w, "hello") }
            else if kind == 1 { http::ws_client_binary(w, "hello") }
            else { http::ws_client_close(w) };
    assert(e.call == "random" && e.code == http::EIO);
    assert(w.phase == http::WscLife.Done && w.session.s.fd == -1);
    var buf: u8[8] = [0; 8];
    assert(http::net_recv(peer, buf) == 0);
    http::net_close(peer);
}

fn main() {
    let key, ok = http::wsc_key();
    assert(ok && key == "ERITFBUWFxgZGhscHR4fIA==" && entropy_calls == 1);
    print("handshake nonce uses all 16 supplied bytes");

    fail_entropy = true;
    let session = http::Session { .. };
    let failed, e = http::ws_client_connect(session, "ws://127.0.0.1:1/");
    assert(e.call == "random" && e.code == http::EIO && failed.session.s.fd == -1);
    print("entropy failure prevents the opening connection");

    fail_entropy = false;
    entropy_calls = 0;
    var w, peer = connected_pair();
    let payload: u8[3] = [1, 2, 3];
    assert(http::ws_client_binary(w, payload).code == 0);
    var binary: u8[9] = [0; 9];
    receive(peer, binary);
    let binary_want: u8[9] = [130, 131, 17, 18, 19, 20, 16, 16, 16];
    assert(binary == binary_want);
    assert(http::wsc_send_frame(w, http::WS_PONG, "").code == 0);
    var empty: u8[6] = [0; 6];
    receive(peer, empty);
    let empty_want: u8[6] = [138, 128, 34, 35, 36, 37];
    assert(empty == empty_want);
    assert(entropy_calls == 2);
    http::wsc_hangup(w);
    http::net_close(peer);
    print("data and empty control frames use fresh four-byte masks");

    for kind in 3 { failed_frame(kind); }
    print("text, binary and close failures send no bytes and close the socket");

    var ping, p = connected_pair();
    let frame: u8[3] = [137, 1, '?'];
    assert(http::net_send(p, frame) == 3);
    let msg, pe = http::ws_client_recv(ping);
    assert(pe.call == "random" && pe.code == http::EIO && ping.session.s.fd == -1);
    var buf: u8[8] = [0; 8];
    assert(http::net_recv(p, buf) == 0);
    http::net_close(p);
    print("automatic pong failure closes without an unmasked reply");

    var closing, c = connected_pair();
    let close_frame: u8[4] = [136, 2, 3, 232];
    assert(http::net_send(c, close_frame) == 4);
    let cm, ce = http::ws_client_recv(closing);
    assert(ce.call == "random" && ce.code == http::EIO && closing.session.s.fd == -1);
    assert(http::net_recv(c, buf) == 0);
    http::net_close(c);
    print("automatic close reply reports entropy failure");

    var invalid, s = connected_pair();
    let masked: u8[2] = [129, 128];
    assert(http::net_send(s, masked) == 2);
    let im, ie = http::ws_client_recv(invalid);
    assert(ie.call == "random" && ie.code == http::EIO && invalid.session.s.fd == -1);
    assert(http::net_recv(s, buf) == 0);
    http::net_close(s);
    print("protocol close reports entropy failure");
}
