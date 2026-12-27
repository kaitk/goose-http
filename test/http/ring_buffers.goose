// Config.ring_buffers far below the connections that send at once: a
// receive that finds no provided buffer free waits for one, and every
// connection is answered, twice, with plain and with direct descriptors.
// Where the ring is emulated, the same holds.
import std;
import http from "../../";
import check from "../";

let CONNS = 64;

thread_fn worker(cfg: http::Config) {
    let e = http::serve(cfg) { req, body, out => http::respond(out, 200, "text/plain", "hello"); };
    if e.code != 0 { http::report(e); }
}

// Sends a request on each of socks before reading any answer, and returns
// how many were answered.
fn round(socks: http::Socket[:]) -> i64 {
    for s in socks {
        let e = http::send_all(s, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n", 5000);
        assert(e.code == 0);
    }
    var answered = 0;
    var got: u8[>..] = [];
    var buf: u8[>..] = [];
    buf.resize(4096, 0);
    for s in socks {
        got.clear();
        while !ends_with(got, "hello") {
            let n = http::recv(s, buf, 5000);
            if n <= 0 { break; }
            got.append(buf[..n]);
        }
        if starts_with(got, "HTTP/1.1 200") && ends_with(got, "hello") { answered++; }
    }
    return answered;
}

fn main() {
    let ports = check::ports(2);
    var w: i64[>..] = [];
    for direct in 2 {
        w.push(thread_spawn(worker, http::Config { address: "127.0.0.1", port: ports + direct as i32, workers: 1,
                                                   ring_buffers: 2, ring_direct: direct == 1, .. }));
    }
    for direct in 2 {
        let port = ports + direct as i32;
        var socks: http::Socket[>..] = [];
        for i in 500 {
            var s, e = http::connect("127.0.0.1", port, 1000);
            if e.code == 0 {
                socks.push(s);
                break;
            }
            sleep_ms(10);
        }
        assert(socks.len == 1);
        while socks.len < CONNS {
            var s, e = http::connect("127.0.0.1", port, 1000);
            assert(e.code == 0);
            socks.push(s);
        }
        for k in 2 { print("direct ", direct == 1, ", round ", k, ": ", round(socks), " of ", CONNS, " answered"); }
        for k in socks.len { http::hangup(socks[k]); }
    }
    http::stop();
    for t in w { thread_wait(t); }
    print("stopped");
}
