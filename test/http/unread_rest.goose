// What a loop reads of bodies that nobody wants, and how much of one at a
// time, on every loop over HTTP/1.1. A body answered before it was read is
// thrown away up to max_drain, and the connection goes on; past it, by its
// content-length or as it comes, the connection closes. One the handler
// dropped (drop_input) is read up to max_drain while its response goes, and no
// further. And on serve_epoll, an upload that comes as fast as the worker reads
// it holds another client's request up for no more than max_read a turn.
// Windows lacks serve_epoll.
import std;
import http from "../../";
import check from "../";

let MAX_DRAIN = 1 << 18;
let FLOOD = 64 << 20;
let POUR_MS = 2000;
let NAPS = 12;

// Bytes of /sink's body since the worker's last nap.
var sunk: i64 = 0;

// Keeps the worker until another client's request waits for it: says on the
// bell, a socket's descriptor, that it naps, and wakes when the bell answers.
// Meanwhile the upload fills what the sockets hold.
fn nap(bell: const u8[:]) {
    let fd, ok = parse_int(bell);
    assert(ok);
    let s = http::Socket { fd: fd as i32 };
    assert(http::send_all(s, "z", 1000).code == 0);
    var rung: u8[1] = [0];
    assert(http::recv(s, rung, 5000) == 1);
}

fn handle(ev: http::Event, out: http::Reply) {
    if ev.kind == http::REQUEST {
        let t = ev.req.target;
        if t == "/drop" {
            http::drop_input(out);
            http::begin(out, 200, -1);
        } else if starts_with(t, "/nap?") {
            nap(t[5..]);
            sunk = 0;
            http::respond(out, 200, "text/plain", "");
        } else if t == "/sunk" { http::respond(out, 200, "text/plain", str(sunk)); }
        else if t != "/sink" { http::respond(out, 200, "text/plain", "early"); }
        return;
    }
    if ev.kind == http::BODY { sunk += ev.data.len; }
    if ev.kind == http::MORE {
        var body: u8[>..] = [];
        body.resize(65536, 'm');
        http::send(out, body);
    }
}

thread_fn worker(cfg: http::Config, kind: i64) {
    var own = cfg;
    own.emulate_ring = kind == 2;
    let e = if kind == 0 { http::serve_epoll(own, false) { ev, st, out => handle(ev, out); } }
            else { http::serve(own, false) { ev, st, out => handle(ev, out); } };
    http::exit_on_error(e);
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

// What answers a request: its last bytes, or "" for a connection that ended.
fn reply(s: http::Socket&) -> u8[>..] {
    var got: u8[>..]  = [];
    var buf: u8[4096] = [0; 4096];
    loop {
        let n = http::recv(s, buf, 3000);
        guard n > 0 else { break; }
        got.append(buf[..n]);
        let head = find(got, "\r\n\r\n");
        guard head >= 0 else { continue; }
        let at = find(got, "content-length: ");
        let k = if at < 0 { find(got, "Content-Length: ") } else { at };
        assert(k >= 0);
        let end = k + 16 + find(got[k + 16..], "\r\n");
        let len, ok = parse_int(got[k + 16..end]);
        assert(ok);
        if got.len >= head + 4 + len { return str(got[head + 4..head + 4 + len]); }
    }
    return str("");
}

// Whether a POST of n bytes, answered early, leaves the connection open: the
// request behind its body is answered too.
fn goes_on(port: i32, n: i64, chunked: bool) -> bool {
    var s = dial(port);
    var out: u8[>..] = [];
    out.append("POST /early HTTP/1.1\r\nHost: x\r\n");
    if chunked { out.append("Transfer-Encoding: chunked\r\n\r\n"); } else { format(out, "Content-Length: ", n, "\r\n\r\n"); }
    var left = n;
    while left > 0 {
        // 0x4000 bytes a chunk.
        let k = min(left, 16384);
        assert(k == 16384);
        if chunked { out.append("4000\r\n"); }
        out.resize(out.len + k, 'b');
        if chunked { out.append("\r\n"); }
        left -= k;
    }
    if chunked { out.append("0\r\n\r\n"); }
    out.append("GET /sunk HTTP/1.1\r\nHost: x\r\n\r\n");
    http::send_all(s, out, 1000);
    var got: u8[>..]  = [];
    var buf: u8[4096] = [0; 4096];
    var answers = 0;
    while answers < 2 {
        let r = http::recv(s, buf, 3000);
        guard r > 0 else { break; }
        got.append(buf[..r]);
        answers = 0;
        var at = 0;
        loop {
            let k = find(got[at..], "HTTP/1.1 200");
            guard k >= 0 else { break; }
            answers++;
            at += k + 12;
        }
    }
    http::hangup(s);
    return answers == 2;
}

// Whether an answer to a POST that announces n bytes, of which few came, ends
// the connection at once.
fn ends(port: i32, n: i64) -> bool {
    var s = dial(port);
    var out: u8[>..] = [];
    format(out, "POST /early HTTP/1.1\r\nHost: x\r\nContent-Length: ", n, "\r\n\r\nfew");
    assert(http::send_all(s, out, 1000).code == 0);
    var buf: u8[4096] = [0; 4096];
    var r:   i64      = 0;
    loop {
        r = http::recv(s, buf, 1000);
        guard r > 0 else { break; }
    }
    http::hangup(s);
    return r == 0;
}

// How much of FLOOD goes out on s in POUR_MS, whose peer may stop reading. A
// peer that reads takes it all in less. macOS goes on queueing some 5 MiB a
// second for one that doesn't, far past its receive buffer.
fn pour(s: http::Socket&) -> i64 {
    var piece: u8[>..] = [];
    piece.resize(65536, 'p');
    var sent: i64 = 0;
    let by = http::net_clock_ms() + POUR_MS;
    while sent < FLOOD && http::net_clock_ms() < by {
        guard http::send_all(s, piece, 1000).code == 0 else { break; }
        sent += piece.len;
    }
    return sent;
}

thread_fn uploader(port: i32) {
    var s = dial(port);
    assert(http::send_all(s, "POST /sink HTTP/1.1\r\nHost: x\r\nContent-Length: 100000000000\r\n\r\n", 1000).code == 0);
    var piece: u8[>..] = [];
    piece.resize(262144, 'u');
    while http::send_all(s, piece, 3000).code == 0 {}
    http::hangup(s);
}

fn main() {
    let names = ["serve_epoll", "serve", "serve, emulated"];
    let kinds = check::loops();
    let port = check::ports(kinds.len as i32);
    for kind, k in kinds {
        thread_spawn(worker, http::Config { address: "127.0.0.1", port: port + k as i32, workers: 1, max_drain: MAX_DRAIN,
                                            max_body: 1 << 40, .. }, kind);
    }
    for kind, k in kinds {
        let at = port + k as i32;
        print(names[kind], ": answered early, the connection goes on after 128 KiB: ", goes_on(at, MAX_DRAIN / 2, false),
              ", 512 KiB: ", goes_on(at, 2 * MAX_DRAIN, false), ", chunked, 128 KiB: ", goes_on(at, MAX_DRAIN / 2, true),
              ", 512 KiB: ", goes_on(at, 2 * MAX_DRAIN, true));
        print("  before the body came: 128 KiB announced ends it: ", ends(at, MAX_DRAIN / 2), ", 512 KiB: ", ends(at, 2 * MAX_DRAIN));
        var s = dial(at);
        assert(http::send_all(s, "POST /drop HTTP/1.1\r\nHost: x\r\nContent-Length: 100000000000\r\n\r\n", 1000).code == 0);
        let sent = pour(s);
        print("  dropped, beside a response nobody reads: less than half of 64 MiB taken: ", sent < FLOOD / 2);
        http::hangup(s);
    }

    thread_spawn(uploader, port);
    sleep_ms(300);
    var naps = dial(port);
    var asks = dial(port);
    // The bell's two ends, the worker's first.
    let a, known = http::address("127.0.0.1");
    let door = http::net_listen(a.ip, 0, 1, 0);
    assert(known && door >= 0);
    let mine = dial(http::net_port(door));
    http::net_poll(door, http::EPOLLIN, 1000);
    let theirs = http::net_accept(door, 0);
    assert(theirs >= 0);
    var most: i64 = 0;
    var waited = 0;
    for i in NAPS {
        assert(http::send_all(naps, str("GET /nap?", theirs, " HTTP/1.1\r\nHost: x\r\n\r\n"), 1000).code == 0);
        var z: u8[1] = [0];
        guard http::recv(mine, z, 5000) == 1 else { break; }
        assert(http::send_all(asks, "GET /sunk HTTP/1.1\r\nHost: x\r\n\r\n", 1000).code == 0);
        sleep_ms(60);
        assert(http::send_all(mine, "w", 1000).code == 0);
        reply(naps);
        let n, ok = parse_int(reply(asks));
        guard ok else { break; }
        waited++;
        most = max(most, n);
    }
    print("serve_epoll, beside an upload: another client's request waited for the worker each time: ", waited == NAPS);
    print("  and was answered after at most 128 KiB more of it: ", most <= 131072);
    exit(0);
}
