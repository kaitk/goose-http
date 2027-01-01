// What new streams add to an h2 connection's output whose socket is full, on
// serve_epoll: requests wait unread once the output holds the larger of
// Config.h2_pass and Config.write_buffer, so at most that and one answer more. A
// client opens its windows wide, asks for N responses of SIZE in one write, and
// reads nothing. Then, while the worker naps, it reads what the kernel had taken:
// the rest of what the handler had answered is what the worker holds.
// h2_blocked_output has the same for serve.
// Windows lacks serve_epoll.
import std;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;

let KIB: i64 = 1024;
let N = 1000;
let SIZE: i64 = 32 * KIB;

var answered: i64 = 0;

// Keeps the worker until the bell, a socket's descriptor, rings again, and says
// on it that it naps.
fn nap(bell: const u8[:]) {
    let fd, ok = parse_int(bell);
    assert(ok);
    let s = http::Socket { fd: fd as i32 };
    assert(http::send_all(s, "z", 1000).code == 0);
    var rung: u8[1] = [0];
    assert(http::recv(s, rung, 20000) == 1);
}

fn handle(ev: http::Event, out: http::Reply) {
    guard ev.kind == http::REQUEST else { return; }
    let t = ev.req.target;
    if starts_with(t, "/nap?") {
        let had = answered;
        nap(t[5..]);
        http::respond(out, 200, "text/plain", str(had));
        return;
    }
    if t == "/answered" {
        http::respond(out, 200, "text/plain", str(answered));
        return;
    }
    answered++;
    var b: u8[>..] = [];
    b.resize(SIZE, 'b');
    http::respond(out, 200, "text/plain", b);
}

thread_fn worker(cfg: http::Config) {
    http::exit_on_error(http::serve_epoll(cfg, false) { ev, st, out => handle(ev, out); });
}

fn dial(port: i32) -> http::Socket {
    for i in 500 {
        let s, e = http::connect("127.0.0.1", port, 1000);
        if e.code == 0 { return s; }
        sleep_ms(10);
    }
    assert(false);
    return http::Socket { .. };
}

fn ask(s: http::Socket, path: const u8[:]) {
    assert(http::send_all(s, str("GET ", path, " HTTP/1.1\r\nHost: x\r\n\r\n"), 1000).code == 0);
}

fn number(s: http::Socket) -> i64 {
    var buf: u8[4096] = [0; 4096];
    let n = http::recv(s, buf, 20000);
    assert(n > 0);
    let k, ok = parse_int(buf[find(buf[..n], "\r\n\r\n") + 4..n]);
    assert(ok);
    return k;
}

fn main() {
    // The bell's two ends, the worker's first.
    let a, known = http::address("127.0.0.1");
    let door = http::net_listen(a.ip, 0, 1, 0);
    assert(known && door >= 0);
    let mine = dial(http::net_port(door));
    http::net_poll(door, http::EPOLLIN, 1000);
    let theirs = http::net_accept(door, 0);
    assert(theirs >= 0);
    let sizes: i64[2][3] = [[64 * KIB, 8 * KIB], [512 * KIB, 8 * KIB], [64 * KIB, 512 * KIB]];
    let port = check::ports(2 * sizes.len as i32);
    var ids: i64[>..] = [];
    for pair, k: i32 in sizes {
        var cfg = http::Config { address: "127.0.0.1", port: port + 2 * k, workers: 1, h2_max_streams: N, write_buffer: pair[1],
                                 write_ms: 60000, idle_ms: 60000, h2_pass: pair[0], .. };
        cfg.listeners.push(http::Listener { port: port + 2 * k + 1, h2c: true });
        ids.push(thread_spawn(worker, cfg));
        var s = dial(port + 2 * k + 1);
        var enc = http::hpack_table();
        var out: u8[>..] = [];
        out.append(http::H2_PREFACE);
        http::h2_write_settings(out, http::H2Settings { initial_window_size: http::H2_MAX_WINDOW, .. });
        http::h2_write_window_update(out, 0, http::H2_MAX_WINDOW - http::H2_INITIAL_WINDOW);
        for i in N {
            var fb: u8[>..] = [];
            http::hpack_encode(enc, fb, ":method", "GET");
            http::hpack_encode(enc, fb, ":scheme", "http");
            http::hpack_encode(enc, fb, ":path", "/");
            http::hpack_encode(enc, fb, ":authority", "localhost");
            http::h2_write_headers(out, 2 * i + 1, fb, true);
        }
        assert(http::send_all(s, out, 5000).code == 0);
        // Until the socket takes no more: the count stays over three of the
        // worker's turns.
        var web = dial(port + 2 * k);
        var last: i64 = -1;
        var same = 0;
        while same < 3 {
            sleep_ms(20);
            ask(web, "/answered");
            let now = number(web);
            if now == last && now > 0 { same++; } else { same = 0; }
            last = now;
        }
        ask(web, str("/nap?", theirs));
        var z: u8[1] = [0];
        assert(http::recv(mine, z, 20000) == 1);
        var taken: i64       = 0;
        var buf:   u8[65536] = [0; 65536];
        loop {
            let n = http::recv(s, buf, 200);
            guard n > 0 else { break; }
            taken += n;
        }
        assert(http::send_all(mine, "w", 1000).code == 0);
        let wrote = number(web) * SIZE;
        // The frames' heads, and the responses', are little beside an answer.
        let held = wrote - taken;
        print("h2_pass ", pair[0] / KIB, " KiB, write_buffer ", pair[1] / KIB, " KiB: answered some ", wrote > 0, ", all ", wrote == N * SIZE,
              ", holds at most the larger and an answer: ", held <= max(pair[0], pair[1]) + SIZE);
        http::hpack_free(enc);
        http::hangup(s);
        http::hangup(web);
    }
    http::stop();
    for id in ids { thread_wait(id); }
}
