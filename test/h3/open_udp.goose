// http::open_listeners opens an h3 listener's UDP sockets too: a UDP port
// that's taken comes back as "udp" with its number, though what holds it has
// SO_REUSEPORT, and the TCP port isn't left open; and a datagram that comes
// before the worker starts is answered once it does, on serve and
// serve_epoll. The datagram asks for a QUIC version there isn't, whose answer
// is Version Negotiation.
// Windows has no UDP.
import std;
import os;
import http from "../../";
import check from "../";
import tls from "github.com/kaitk/goose-tls@b55ecfd414ff4fc7a75abab62f3ddce43b6ab232";
import http.tls;
import http.h3;

thread_fn worker(cfg: http::Config, ctx: tls::Context, epoll: bool) {
    var server = http::tls_server(ctx);
    var h3 = http::h3_server(ctx);
    let e = if epoll {
        http::serve_epoll(cfg, server, h3) { req, body, out => http::respond(out, 200, "text/plain", "x"); }
    } else {
        http::serve(cfg, server, h3) { req, body, out => http::respond(out, 200, "text/plain", "x"); }
    };
    http::release(h3);
    http::release(server);
    http::exit_on_error(e);
}

// 127.0.0.1 and port as the system's sockaddr_in: macOS's begins with its
// length, and its family is a byte.
fn local(port: i32) -> http::UdpPeer {
    var p = http::UdpPeer { len: 16, addr: [0; 28] };
    if file_exists("/proc/version") { p.addr[0] = 2; } else { p.addr[0] = 16; p.addr[1] = 2; }
    p.addr[2] = (port / 256) as u8;
    p.addr[3] = (port % 256) as u8;
    p.addr[4] = 127;
    p.addr[7] = 1;
    return p;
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
    let ctx, made = tls::server(chain, key, ["h3", "http/1.1"]);
    assert(made);
    let a, ok = http::address("127.0.0.1");
    let port = check::ports(2);
    var ids: i64[>..] = [];
    for epoll in 2 {
        print(["serve:", "serve_epoll:"][epoll]);
        let at = port + epoll as i32;
        let cfg = http::Config { address: "127.0.0.1", port: at, workers: 1, tls: true, h3: true, .. };
        let taken = http::net_udp_open(a.ip, at, http::REUSEPORT);
        assert(taken >= 0);
        let e = http::open_listeners(cfg);
        print("  UDP taken: ", e.call, ", in use ", e.code == http::EADDRINUSE, ", its port ", e.port == at);
        http::net_close(taken);
        let tcp = http::net_listen(a.ip, at, 1, 0);
        print("  TCP left closed: ", tcp >= 0);
        http::net_close(tcp);
        http::exit_on_error(http::open_listeners(cfg));

        let me = http::net_udp_open(a.ip, 0, 0);
        assert(me >= 0);
        var ask: u8[>..] = [0xc0, 0x1a, 0x2a, 0x3a, 0x4a, 8, 1, 2, 3, 4, 5, 6, 7, 8, 0];
        ask.resize(1200, 0);
        assert(http::net_udp_send(me, ask, [1200 as i32], [local(at)], false) == 1);
        ids.push(thread_spawn(worker, cfg, ctx, epoll == 1));
        http::net_poll(me, http::EPOLLIN, 10000);
        var buf:   u8[2048] = [0; 2048];
        var sizes: i32[1]   = [0];
        var from = [local(0)];
        let n = http::net_udp_recv(me, buf, 2048, sizes, from);
        print("  an early datagram: ", if n == 1 && buf[0] >= 0x80 && buf[1..5] == "\0\0\0\0" { "Version Negotiation" } else { "nothing" });
        http::net_close(me);
    }
    http::stop();
    for id in ids { thread_wait(id); }
    let free = http::net_udp_open(a.ip, port, 0);
    print("UDP free after the stop: ", free >= 0);
    tls::free(ctx);
}
