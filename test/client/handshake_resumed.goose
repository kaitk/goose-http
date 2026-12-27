// A client's TLS handshake whose deadline passes while TLS has bytes to send,
// its ClientHello and then its Finished: it fails with ETIMEDOUT, and goes on
// with a later deadline, the bytes still there to send.
import std;
import http from "../../";
import tls from "github.com/kaitk/goose-tls@05807d55ed493c47ff70e686040b8aac9680e09f";
import http.client;

fn say(what: const u8[:], e: http::Error) {
    if e.code == 0 { print(what, ": ok"); }
    else { print(what, ": ", e.call, if e.code == http::ETIMEDOUT { " ETIMEDOUT" } else { " failed" }); }
}

// What fd has within 2 s goes to c; false for none.
fn pump(fd: i32, c: tls::Conn) -> bool {
    var buf: u8[16384] = [0; 16384];
    guard http::ready_by(http::Socket { fd: fd }, http::READABLE, http::deadline(2000)) > 0 else { return false; }
    let n = http::net_recv(fd, buf);
    return n > 0 && tls::feed(c, buf[..n]) == n;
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
    let ctx, made = tls::server(chain, key, ["http/1.1"]);
    assert(made);
    let a, ok = http::address("127.0.0.1");
    let lfd = http::net_listen(a.ip, 0, 16, 0);
    assert(ok && lfd >= 0);

    var s, trusted = http::session_trusting(chain, 5000);
    assert(trusted);
    let sock, e = http::connect("127.0.0.1", http::net_port(lfd), 5000);
    assert(e.code == 0);
    s.s = sock;
    s.c = tls::connect(s.ctx, "localhost");
    let fd = http::net_accept(lfd, 0);
    let server = tls::accept(ctx);
    assert(fd >= 0);

    s.deadline = http::deadline(0) - 1;
    say("the ClientHello, past the deadline", http::handshake(s));
    s.deadline = http::deadline(50);
    say("50 ms later, the server silent", http::handshake(s));
    print("  the server has the ClientHello: ", pump(fd, server));
    assert(tls::handshake(server) == tls::WANT_INPUT);
    var out: u8[16384] = [0; 16384];
    let n = tls::drain(server, out);
    assert(http::send_all(http::Socket { fd: fd }, out[..n], 2000).code == 0);
    assert(pump(sock.fd, s.c));
    s.deadline = http::deadline(0) - 1;
    say("the Finished, past the deadline", http::handshake(s));
    s.deadline = http::deadline(5000);
    say("with more time", http::handshake(s));
    print("  the server has the Finished: ", pump(fd, server) && tls::handshake(server) == 0);
    s.deadline = http::deadline(0) - 1;
    say("nothing to send, past the deadline", http::flush(s));

    http::free(s);
    tls::free(server);
    tls::free(ctx);
    http::net_close(fd);
    http::net_close(lfd);
}
