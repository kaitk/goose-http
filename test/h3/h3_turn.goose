// What one call of the worker's takes of HTTP/3's sockets, so that one client
// doesn't keep the others waiting: h3_ready reads 8 batches of 32 datagrams, and
// h3_flush sends 256 for a connection. The rest stays for the next turn, and goes
// then. In simulated time, as h3_simulated.
import std;
import http from "../../";
import check from "../";
import check.h3client;
import tls from "github.com/kaitk/goose-tls@v0.0.12";
import http.tls;
import http.h3;

root struct Loop { srv: http::TlsServer, h3: http::H3Server, cfg: http::Config, now: i64 = 1000 }

var fresh = false;

fn handle(ev: http::Event, out: http::Reply) {
    guard ev.kind == http::REQUEST else { return; }
    var b: u8[>..] = [];
    b.resize(1 << 20, 'b');
    http::respond(out, 200, "text/plain", b);
}

fn ready(l: Loop&) {
    var p = http::H3Pair<http::OneContext, bool> { t: l.srv, h: l.h3 };
    http::h3_ready(p, 0, l.cfg, fresh, "", l.now) { ev, st, out => handle(ev, out); };
}

fn turn(l: Loop&) {
    l.now += 5;
    h3client::settle();
    ready(l);
    var p = http::H3Pair<http::OneContext, bool> { t: l.srv, h: l.h3 };
    http::h3_tick(p, l.cfg, fresh, "", l.now) { ev, st, out => handle(ev, out); };
}

// How many datagrams wait on socket fd, which this takes.
fn waiting(fd: i32) -> i64 {
    var buf: u8[2048] = [0; 2048];
    var n = 0;
    while http::net_recv(fd, buf) >= 0 { n++; }
    return n;
}

// The packets of 1-RTT that connection ci has sent.
fn sent(ci: i64) -> i64 { return http::h3conns[ci].sp[2].next_pn; }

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
    let port = check::ports(1);
    var l = Loop {
        srv: http::tls_server(ctx), h3: http::h3_server(), cfg: http::Config { port: port, h3: true, .. }, ..
    };
    http::h3max_conns = 4;
    assert(random_bytes(http::h3token_key));
    let a, ok = http::address("127.0.0.1");
    let fd = http::net_udp_open(a.ip, port, 0);
    assert(ok && fd >= 0);
    http::h3fds.push(fd);

    var c = h3client::open(ctx, port, h3client::Hello { window: 1 << 24, .. });
    for i in 40 {
        guard !c.confirmed else { break; }
        turn(l);
        h3client::take(c, 1);
    }
    assert(c.confirmed);

    // Datagrams too short to be a packet, once what the client still sent is out
    // of the way.
    h3client::settle();
    waiting(fd);
    let from = http::net_udp_open(a.ip, 0, 0);
    let to:   http::UdpPeer[1] = [h3client::local(port, false)];
    let size: i32[1]           = [1];
    for i in 300 { assert(http::net_udp_send(from, "x", size, to, false) == 1); }
    h3client::settle();
    ready(l);
    print("300 datagrams wait: h3_ready takes ", 300 - waiting(fd));

    // A window that lets the whole response go.
    var ci: i64 = 0;
    while !http::h3conns[ci].live { ci++; }
    http::h3conns[ci].cwnd = 1 << 30;
    c.skim = true;
    h3client::request(c, 0, "GET", "/");
    h3client::settle();
    let before = sent(ci);
    ready(l);
    print("a response of 1 MiB: h3_ready, which calls h3_flush once, sends ", sent(ci) - before, " datagrams");
    http::h3_flush(ci, l.now);
    print("  and h3_flush again ", sent(ci) - before - 256);
    for i in 400 {
        guard !h3client::over(h3client::stream(c, 0)) else { break; }
        turn(l);
        h3client::take(c, 1);
    }
    print("  and the rest in later turns: whole ", h3client::stream(c, 0).fin);
    h3client::close(c);
    http::net_close(from);
}
