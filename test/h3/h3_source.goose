// A UDP listener on every address answers from the address a datagram came
// to, not the one the kernel would pick: Version Negotiation, a handshake and
// a response long enough for GSO, a Retry, a refused ALPN, and a close, on a
// listener on :: and one on 0.0.0.0, on each loop. A connection's datagrams to
// another address are answered from its own. And the shim's side alone: the address each
// datagram came to, over IPv6 too, a run with GSO that changes its address,
// and an address that isn't this machine's, refused.
// The clients ask 127.0.0.2, which Linux has. macOS doesn't unless it's added
// to lo0, so there they ask 127.0.0.1, and a client at ::1 asks lo0's fe80::1.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;
import http.h3;

let BODY = 60000;

thread_fn worker(cfg: http::Config, ctx: tls::Context, epoll: bool) {
    var server = http::tls_server(ctx);
    var h3 = http::h3_server();
    fn answer(out: http::Reply) {
        var b: u8[>..] = [];
        b.resize(BODY, 'x');
        http::respond(out, 200, "text/plain", b);
    }
    let e = if epoll {
        http::serve_epoll(cfg, server, h3) { req, body, out => answer(out); }
    } else {
        http::serve(cfg, server, h3) { req, body, out => answer(out); }
    };
    http::release(server);
    http::exit_on_error(e);
}

fn same_address(a: const http::UdpPeer&, b: const http::UdpPeer&) -> bool {
    return a.len == b.len && a.addr[..a.len] == b.addr[..b.len];
}

// A socket on text's address, and port, or one the system picks.
fn socket(text: const u8[:], port: i32 = 0) -> i32 {
    let a, ok = http::address(text);
    let fd = http::net_udp_open(a.ip, port, 0);
    assert(ok && fd >= 0);
    return fd;
}

// The next datagram on fd: its first byte, and where it came from and to.
fn next(fd: i32) -> u8, http::UdpPeer {
    var buf:   u8[2048] = [0; 2048];
    var sizes: i32[1]   = [0];
    // What a call before this one left mustn't stay.
    var from = [http::UdpPeer { len: 0, addr: [0; 28], local: [9; 16] }];
    http::net_poll(fd, http::EPOLLIN, 5000);
    assert(http::net_udp_recv(fd, buf, 2048, sizes, from) == 1);
    return buf[0], from[0];
}

fn is_local(p: const http::UdpPeer&, text: const u8[:]) -> bool {
    let a, ok = http::address(text);
    assert(ok);
    return p.local == a.ip;
}

// Whether a QUIC version there isn't is answered from to, with Version
// Negotiation.
fn negotiates(me: i32, to: http::UdpPeer) -> bool {
    var ask: u8[>..] = [0xc0, 0x1a, 0x2a, 0x3a, 0x4a, 8, 1, 2, 3, 4, 5, 6, 7, 8, 0];
    ask.resize(1200, 0);
    assert(http::net_udp_send(me, ask, [1200 as i32], [to], false) == 1);
    let first, from = next(me);
    return first >= 0x80 && same_address(from, to);
}

fn serves(ctx: tls::Context, port: i32, host: u8) {
    let me = socket("127.0.0.1");
    print("  Version Negotiation: ", negotiates(me, h3client::local(port, false, host)));
    http::net_close(me);

    var c = h3client::open(ctx, port, h3client::Hello { host: host, .. });
    c.skim = true;
    h3client::until(c, 3000) { it.confirmed || it.strays > 0 };
    print("  a handshake: ", c.confirmed, ", from elsewhere ", c.strays);
    if c.confirmed {
        h3client::request(c, 0, "GET", "/");
        h3client::until(c, 5000) { h3client::over(h3client::stream(it, 0)) };
        print("  a long response: ", h3client::stream(c, 0).len > BODY, ", from elsewhere ", c.strays);

        // Its packets to another address are answered from its own.
        if host != 1 {
            let to = c.to;
            c.to = h3client::local(port, false, 1);
            let pn = c.next_pn[2];
            h3client::send_ping(c);
            c.to = to;
            h3client::until(c, 3000) { it.strays > 0 || it.acked.len > pn && it.acked[pn] };
            assert(c.strays == 0 && c.acked.len > pn && c.acked[pn]);
        }
        h3client::request(c, 4, "GET", "/");
        h3client::until(c, 5000) { h3client::over(h3client::stream(it, 4)) };
        print("  and another: ", h3client::stream(c, 4).fin);

        // HANDSHAKE_DONE is the server's alone to send.
        h3client::send(c, 2, "\x1e");
        h3client::until(c, 3000) { it.closed || it.strays > 0 };
        print("  a close: ", c.closed, ", code ", c.code);
    }
    h3client::close(c);

    var r = h3client::open(ctx, port, h3client::Hello { host: host, alpn: "other", .. });
    h3client::until(r, 3000) { it.closed || it.strays > 0 };
    print("  a refused ALPN: ", r.closed, ", code ", r.code);
    h3client::close(r);

    // One client that hasn't shown its address is a quarter of max_conns, and
    // the next gets a Retry.
    var silent = h3client::open(ctx, port, h3client::Hello { host: host, .. });
    silent.mute = true;
    h3client::take(silent, 1000);
    var t = h3client::open(ctx, port, h3client::Hello { host: host, .. });
    h3client::until(t, 3000) { it.confirmed || it.strays > 0 };
    print("  through a Retry: ", t.confirmed, ", retries ", t.retries);
    // Or the stop waits grace_ms for it. The silent one stays silent.
    if t.confirmed { h3client::leave(t); }
    h3client::close(t);
    h3client::close(silent);
}

// The shim alone, between a socket on every address, any, and a client's.
fn alone(any: const u8[:], linux: bool) {
    let host: u8 = if linux { 2 } else { 1 };
    let v6 = any == "::";
    let s = socket(any);
    let c = socket("127.0.0.1");
    let port = http::net_port(s);
    fn say(fd: i32, to: http::UdpPeer) { assert(http::net_udp_send(fd, "?", [1 as i32], [to], false) == 1); }

    say(c, h3client::local(port, false, host));
    let first, from = next(s);
    print("  the address it came to: ", first == '?' && is_local(from, if linux { "127.0.0.2" } else { "127.0.0.1" }));

    // Two from one address and two from another, in one call with GSO.
    var one = from;
    one.local[15] = 1;
    assert(http::net_udp_send(s, "aabbccdd", [2 as i32, 2, 2, 2], [from, from, one, one], true) == 4);
    var right = 0;
    for i in 4 {
        let b, at = next(c);
        let want = h3client::local(port, false, if i < 2 { host } else { 1 });
        if b == 'a' + i && same_address(at, want) { right++; }
        assert(at.local == [0 as u8; 16]);
    }
    print("  four in one call: ", right);

    // One longer than its slot has size 0.
    let long: u8[3000] = [0; 3000];
    assert(http::net_udp_send(c, long, [3000 as i32], [h3client::local(port, false, host)], false) == 1);
    var buf:   u8[2048] = [0; 2048];
    var sizes: i32[1]   = [1];
    var cut = [from];
    http::net_poll(s, http::EPOLLIN, 5000);
    print("  one cut short: ", http::net_udp_recv(s, buf, 2048, sizes, cut) == 1 && sizes[0] == 0);

    if v6 {
        let c6 = socket("::1");
        say(c6, h3client::local(port, true));
        let _, from6 = next(s);
        print("  over IPv6: ", is_local(from6, "::1"));
        // The kernel takes the address named, so it refuses one it hasn't.
        var far = from6;
        far.local = [0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1];
        print("  from an address that isn't here: ", http::net_udp_send(s, "x", [1 as i32], [far], false) < 0);
        if !linux {
            // lo0, whose fe80::1 needs its index, is interface 1.
            var link = h3client::local(port, true);
            link.addr[8] = 0xfe;
            link.addr[9] = 0x80;
            link.addr[24] = 1;
            say(c6, link);
            let _, back = next(s);
            assert(is_local(back, "fe80::1"));
            say(s, back);
            let _, at = next(c6);
            assert(same_address(at, link));
        }
        http::net_close(c6);
    }
    http::net_close(s);
    http::net_close(c);
}

fn main() {
    let linux = file_exists("/proc/version");
    for any in ["::", "0.0.0.0"] {
        print("a socket on ", any, ":");
        alone(any, linux);
    }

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
    let port = check::ports(6);
    var ids: i64[>..] = [];
    let names = ["serve_epoll", "serve", "serve, emulated"];
    for i in 6 {
        // With no address, UDP is on ::.
        let cfg = http::Config { address: if i < 3 { "" } else { "0.0.0.0" }, port: port + i as i32, workers: 1, tls: true, h3: true,
                                 max_conns: 4, emulate_ring: i % 3 == 2, .. };
        http::exit_on_error(http::open_listeners(cfg));
        ids.push(thread_spawn(worker, cfg, ctx, i % 3 == 0));
        print(names[i % 3], if i < 3 { ", every address:" } else { ", 0.0.0.0:" });
        serves(ctx, port + i as i32, if linux { 2 } else { 1 });
    }
    http::stop();
    for id in ids { thread_wait(id); }
    tls::free(ctx);
}
