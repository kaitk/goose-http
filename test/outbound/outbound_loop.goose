// Outbound connections on serve_epoll's loop and serve's (socket.goose): each
// route connects to a backend thread in the program, waits with wait_socket,
// and answers with what came back: a round trip, a large send, a backend that
// closes, a refused connect, a connect that times out against a full backlog,
// and a socket hung up at TIMEOUT, which the backend must see closed before
// it takes the next connection. On serve's ring, io_uring or its emulation, a
// socket that becomes readable after its wait timed out doesn't wake the
// exchange's next wait. A socket hung up in the call that waits on it closes
// at once, and the wait times out rather than wake. A handler
// that answers in the call that waited, over HTTP/1.1 or h2c, a stream reset
// while it waits, and one refused 413 for its body while it waits, each hang
// up a socket that the backend must see closed, as at TIMEOUT. A tunnel
// upgrades at its backend's answer and passes bytes both ways, those the
// client sent while it waited included, over HTTP/1.1. An upload whose
// handler takes its body, then holds it at its first piece until its backend
// answers, gets no piece meanwhile and the rest in order after, over
// HTTP/1.1 and h2c. serve runs
// every route twice: on its own ring, then with Config.emulate_ring. The loops
// listen on Unix sockets in the TMPDIR test/run_tests.py gives each run, so
// parallel runs share no port.
import std;
import os;
import http from "../../";
import check from "../";
import http.hpack;
import http.h2frame;

// A Unix socket's address in TMPDIR, or in the working directory without it.
// A Unix socket can't be made on every filesystem, such as WSL's /mnt/c.
fn unix_address(name: const u8[:]) -> u8[>..] {
    var dir: u8[>..] = [];
    var a:   u8[>..] = [];
    if env("TMPDIR", dir) && dir.len > 0 { format(a, "unix:", dir, "/", name); }
    else { format(a, "unix:", name); }
    return a;
}

let LARGE = 4 << 20;

// Where the loops listen, and the ports a route connects to: the backend, one
// nothing listens on, and one whose backlog is full.
struct Ports { backend: i32, refused: i32, full: i32 }

fn listener(backlog: i32) -> i32, i32 {
    let a, ok = http::address("127.0.0.1");
    assert(ok);
    let fd = http::net_listen(a.ip, 0, backlog, 0);
    assert(fd >= 0);
    return fd, http::net_port(fd);
}

// Where a SYN to a full backlog goes unanswered. macOS 27 answers it with a
// SYN cookie, so the connect completes and is then reset, but there 127.0.0.2,
// which lo0 routes and doesn't own, drops every SYN. Linux and Windows own all
// of 127/8: where 127.0.0.2 binds, 127.0.0.1's full backlog drops them.
fn silent_host() -> const u8[:] {
    let a, ok = http::address("127.0.0.2");
    assert(ok);
    let fd = http::net_listen(a.ip, 0, 1, 0);
    if fd < 0 { return "127.0.0.2"; }
    http::net_close(fd);
    return "127.0.0.1";
}

fn send_text(fd: i32, text: const u8[:]) {
    var at = 0;
    while at < text.len {
        let n = http::net_send(fd, text[at..]);
        assert(n > 0);
        at += n;
    }
}

// The backend, blocking, one connection after another, by the first byte
// each sends: p answers pong to each p, c counts the bytes until the client
// shuts its side and answers the count, w reads until the client closes, or
// for 10 s, so a socket left open fails the next route rather than the run,
// and answers nothing, e says whether the client closes within 500 ms, h
// takes the next connection on tell, sends it h, and answers go once that
// connection sends a byte, x closes at once, and q ends.
thread_fn backend(by: i64, lfd: i32, tell: i32) {
    var buf: u8[>..] = [];
    buf.resize(65536, 0);
    loop {
        let fd = http::net_accept(lfd, 0);
        assert(fd >= 0);
        var quit = false;
        var counting = false;
        var count = 0;
        loop {
            let n = http::net_recv(fd, buf);
            if n <= 0 { break; }
            if counting {
                count += n;
                continue;
            }
            let cmd = buf[0];
            if cmd == 'q' { quit = true; break; }
            if cmd == 'x' { break; }
            if cmd == 'p' {
                for i in n { send_text(fd, "pong"); }
            } else if cmd == 'c' {
                counting = true;
                count = n;
            } else if cmd == 'w' {
                let until = http::deadline(10000);
                while http::ready_by(http::Socket { fd: fd }, http::READABLE, until) > 0 && http::net_recv(fd, buf) > 0 {}
                break;
            } else if cmd == 'e' {
                let until = http::deadline(500);
                var closed = false;
                while http::ready_by(http::Socket { fd: fd }, http::READABLE, until) > 0 {
                    let m = http::net_recv(fd, buf);
                    if m <= 0 {
                        closed = m == 0;
                        break;
                    }
                }
                check::say(str("the backend: ", if closed { "closed at once" } else { "still open" }));
                break;
            } else if cmd == 'h' {
                let t = http::net_accept(tell, 0);
                assert(t >= 0);
                send_text(t, "h");
                http::net_recv(t, buf);
                http::net_close(t);
                // The proxy may have answered, and closed, already.
                http::net_send(fd, "go");
            }
        }
        if counting {
            var text: u8[>..] = [];
            format(text, count);
            send_text(fd, text);
        }
        http::net_close(fd);
        if quit { break; }
    }
    http::net_close(lfd);
    http::net_close(tell);
    check::said(by);
}

let PING:        u8 = 1;
let LARGE_SEND:  u8 = 2;
let CLOSES:      u8 = 3;
let HANGUP:      u8 = 4;
let STALE:       u8 = 5;
let RESET:       u8 = 6;
let ANSWERED:    u8 = 7;
let BIG:         u8 = 8;
let TUNNEL:      u8 = 9;
let CUT:         u8 = 10;
let HELD:        u8 = 11;
let UPLOAD:      u8 = 12;
let OPEN_BIG:    u8 = 13;
let DROPPED:     u8 = 14;
let UPLOAD_HELD: u8 = 15;

// A request's state: its backend socket, what it's doing, and what it got.
// /upload-held's body: whether it's held, and whether the backend has
// answered, the bytes taken, the pieces taken while held, and whether its
// bytes came in order, its a's before its b's.
struct St {
    s:          http::Socket = http::Socket { .. },
    route:      u8           = 0,
    connecting: bool         = false,
    timed_out:  bool         = false,
    upgraded:   bool         = false,
    connect_ms: i64          = 300,
    sent:       i64          = 0,
    got:        u8[..32]     = [],
    held:       bool         = false,
    released:   bool         = false,
    taken:      i64          = 0,
    early:      i64          = 0,
    last:       u8           = 'a',
    in_order:   bool         = true,
}

fn answer(st: St&, out: http::Reply, status: i32, body: const u8[:]) {
    http::hangup(st.s);
    http::respond(out, status, "text/plain", body);
}

fn failed(st: St&, out: http::Reply, e: http::Error) {
    var text: u8[>..] = [];
    format(text, e.call, " ");
    if e.code == http::ECONNREFUSED { text.append("refused"); }
    else if e.code == http::ENOSYS { text.append("ENOSYS"); }
    else { format(text, e.code); }
    answer(st, out, 502, text);
}

// kept is the socket /answered leaves to the worker's next request.
fn handle(ev: http::Event, st: St&, out: http::Reply, ports: Ports, large: const u8[:], kept: http::Socket&) {
    if ev.kind == http::REQUEST {
        http::hangup(kept);
        let path = http::path_of(ev.req.target);
        var port = ports.backend;
        if path == "/ping" { st.route = PING; }
        else if path == "/large" { st.route = LARGE_SEND; }
        else if path == "/closes" { st.route = CLOSES; }
        else if path == "/hangup" { st.route = HANGUP; }
        else if path == "/dropped" { st.route = DROPPED; }
        else if path == "/stale" { st.route = STALE; }
        else if path == "/reset" { st.route = RESET; }
        else if path == "/answered" { st.route = ANSWERED; }
        else if path == "/big" { st.route = BIG; }
        else if path == "/upgrade" { st.route = TUNNEL; }
        else if path == "/cut" { st.route = CUT; }
        else if path == "/upload" { st.route = UPLOAD; }
        else if path == "/upload-held" { st.route = UPLOAD_HELD; }
        else if path == "/open-big" {
            // A response begun, then a wait that takes a body past max_body.
            st.route = OPEN_BIG;
            http::begin(out, 200, -1);
            http::send(out, "started");
            http::later(out, 5000);
            http::take_input(out);
            return;
        }
        else if path == "/held" {
            st.route = HELD;
            http::upgrade(out, "held");
            return;
        }
        else if path == "/refused" { st.route = PING; port = ports.refused; }
        else if path == "/timeout" { st.route = PING; port = ports.full; }
        else { http::respond(out, 404, "text/plain", ""); return; }
        let s, e = http::connect_start(if port == ports.full { silent_host() } else { "127.0.0.1" }, port);
        // A refused connect may fail at once.
        guard e.code == 0 else { failed(st, out, e); return; }
        st.s = s;
        st.connecting = true;
        // Only /timeout's connect is meant to time out: the others have time
        // to spare on a loaded machine.
        st.connect_ms = if port == ports.full { 300 } else { 3000 };
        let w = http::wait_socket(out, st.s, http::WRITABLE, st.connect_ms);
        guard w.code == 0 else { failed(st, out, w); return; }
        if st.route == UPLOAD { http::take_input(out); }
        return;
    }
    // /upload's first piece, taken while the exchange waits, asks the backend
    // for its answer, which comes before the upload ends: the client sends
    // the start of a long body and then nothing.
    if ev.kind == http::BODY && st.route == UPLOAD {
        if st.sent == 0 {
            st.sent = 1;
            if !st.connecting {
                assert(http::send(st.s, "p") == 1);
                st.sent = 2;
            }
        }
        return;
    }
    // /upload-held takes its body once connected, and at its first piece asks
    // the backend for an answer, which comes only once the client has sent
    // the rest, and holds the body until then.
    if ev.kind == http::BODY && st.route == UPLOAD_HELD {
        if st.held && !st.released { st.early++; }
        for b in ev.data {
            if b < st.last || b > 'b' { st.in_order = false; }
            st.last = b;
        }
        st.taken += ev.data.len;
        if !st.held {
            st.held = true;
            assert(http::send(st.s, "h") == 1);
            http::hold_input(out);
        }
        return;
    }
    if ev.kind == http::END && st.route == UPLOAD_HELD {
        var text: u8[>..] = [];
        format(text, st.taken, " bytes", if st.in_order { " in order" } else { " out of order" }, ", ", st.early,
               " pieces while held");
        answer(st, out, 200, text);
        return;
    }
    if ev.kind == http::CLOSED {
        http::hangup(st.s);
        return;
    }
    if st.route == OPEN_BIG {
        if ev.kind == http::TIMEOUT || ev.kind == http::END { http::end(out); }
        return;
    }
    // /held echoes each piece, then waits with the client's bytes held
    // back, and marks the wait's end with T: a piece sent during the wait
    // comes after the T. The wait is long enough that only a client stalled
    // for a second sends its piece after it, or reads a second T. It asks
    // for the wait again after hold_input, which keeps the hold.
    if st.route == HELD {
        if ev.kind == http::BODY {
            http::send(out, "[");
            http::send(out, ev.data);
            http::send(out, "]");
            http::later(out, 1000);
            http::hold_input(out);
            http::later(out, 1000);
        } else if ev.kind == http::TIMEOUT {
            http::send(out, "T");
        }
        return;
    }
    // /cut's response, part sent, ends short at the backend's close, as a
    // proxy's does when its upstream fails: the connection closes with it.
    if st.route == CUT && ev.kind == http::TIMEOUT {
        assert(http::send(st.s, "x") == 1);
        http::wait_socket(out, st.s, http::READABLE, 5000);
        return;
    }
    // A tunnel's client bytes, after the 101, go on to the backend while the
    // exchange waits for its answer.
    if ev.kind == http::BODY && st.upgraded {
        assert(http::send(st.s, ev.data) == ev.data.len);
        return;
    }
    if ev.kind == http::TIMEOUT && st.upgraded {
        http::end(out);
        return;
    }
    if ev.kind == http::TIMEOUT {
        if st.route == DROPPED && !st.connecting {
            answer(st, out, 200, "timed out");
            return;
        }
        if st.route == HANGUP && !st.connecting {
            answer(st, out, 200, "hung up");
            return;
        }
        if st.route == STALE && !st.connecting && !st.timed_out {
            // The backend answers once this side shuts, while the exchange
            // waits for something else.
            st.timed_out = true;
            http::net_shutdown(st.s.fd, http::SHUT_WR);
            http::later(out, 200);
            return;
        }
        answer(st, out, if st.timed_out { 200 } else { 504 },
               if st.timed_out { "no stale wake" } else if st.connecting { "connect timed out" } else { "timed out" });
        return;
    }
    guard ev.kind == http::WAKE && ev.tag == http::SOCKET_READY else { return; }
    if st.timed_out {
        answer(st, out, 500, "stale wake");
        return;
    }
    if st.route == DROPPED && !st.connecting {
        answer(st, out, 500, "woken by a socket hung up");
        return;
    }
    if st.connecting {
        let c = http::connected(st.s);
        if c.code == http::EINPROGRESS {
            http::wait_socket(out, st.s, http::WRITABLE, st.connect_ms);
            if st.route == UPLOAD { http::take_input(out); }
            return;
        }
        guard c.code == 0 else { failed(st, out, c); return; }
        st.connecting = false;
        if st.route == PING { assert(http::send(st.s, "pp") == 2); }
        if st.route == TUNNEL { assert(http::send(st.s, "p") == 1); }
        if st.route == CLOSES { assert(http::send(st.s, "x") == 1); }
        if st.route == HANGUP || st.route == RESET || st.route == ANSWERED || st.route == BIG {
            assert(http::send(st.s, "w") == 1);
        }
        if st.route == STALE { assert(http::send(st.s, "c") == 1); }
        // A socket hung up in the call that waits on it: nothing watches it
        // after, so the wait times out, and the backend sees it close at once.
        if st.route == DROPPED {
            assert(http::send(st.s, "e") == 1);
            http::wait_socket(out, st.s, http::READABLE, 2000);
            http::hangup(st.s);
            return;
        }
        if st.route == UPLOAD && st.sent == 1 {
            assert(http::send(st.s, "p") == 1);
            st.sent = 2;
        }
        if st.route == UPLOAD_HELD {
            http::wait_socket(out, st.s, http::READABLE, 5000);
            http::take_input(out);
            return;
        }
        // Its part goes out before the backend is asked to close.
        if st.route == CUT {
            http::begin(out, 200, 10);
            http::send(out, "part");
            http::later(out, 100);
            return;
        }
        // The backend answers neither. The first sends a part of the
        // response, so the client knows to reset the stream while it waits;
        // the second answers in the call that waited, which ends the wait,
        // and keeps the socket, as a pool would, for the next request to
        // hang up.
        if st.route == RESET {
            http::begin(out, 200, -1);
            http::send(out, "waiting");
            http::wait_socket(out, st.s, http::READABLE, 5000);
            return;
        }
        if st.route == ANSWERED {
            http::wait_socket(out, st.s, http::READABLE, 5000);
            kept = st.s;
            st.s = http::Socket { .. };
            http::respond(out, 200, "text/plain", "answered");
            return;
        }
    }
    // The backend's answer: the rest of the body is taken now.
    if st.route == UPLOAD_HELD {
        st.released = true;
        http::hangup(st.s);
        http::later(out, 5000);
        http::take_input(out);
        return;
    }
    if st.route == LARGE_SEND && st.sent < large.len {
        while st.sent < large.len {
            let n = http::send(st.s, large[st.sent..]);
            if n == -http::EAGAIN {
                http::wait_socket(out, st.s, http::WRITABLE, 5000);
                return;
            }
            guard n > 0 else { failed(st, out, http::Error { call: "send", code: -n }); return; }
            st.sent += n;
        }
        http::net_shutdown(st.s.fd, http::SHUT_WR);
    }
    var buf: u8[64] = [0; 64];
    loop {
        let n = http::recv(st.s, buf);
        if n == -http::EAGAIN {
            // The backend answers neither of these yet.
            let quiet = st.route == HANGUP || st.route == STALE;
            http::wait_socket(out, st.s, http::READABLE, if quiet { 50 } else { 5000 });
            if st.route == UPLOAD { http::take_input(out); }
            return;
        }
        guard n >= 0 else { failed(st, out, http::Error { call: "recv", code: -n }); return; }
        // The backend's first pong lets the tunnel upgrade, as a proxy does
        // once its upstream has answered 101; what it sends after goes to
        // the client.
        if st.route == CUT && n == 0 {
            http::hangup(st.s);
            http::end(out);
            return;
        }
        if st.route == TUNNEL && st.upgraded {
            if n == 0 { http::end(out); return; }
            http::send(out, buf[..n]);
            continue;
        }
        if n == 0 {
            var text: u8[>..] = [];
            format(text, "closed after \"", st.got, "\"");
            answer(st, out, 200, text);
            return;
        }
        for b in buf[..n] { st.got.push(b); }
        if st.route == TUNNEL && st.got.len == 4 {
            http::upgrade(out, "tunnel");
            st.upgraded = true;
            continue;
        }
        if st.route == UPLOAD && st.got.len == 4 {
            answer(st, out, 200, "heard during the upload");
            return;
        }
        if st.route == PING && st.got.len == 8 {
            answer(st, out, 200, st.got);
            return;
        }
    }
}

thread_fn worker(cfg: http::Config, ports: Ports) {
    var large: u8[>..] = [];
    large.resize(LARGE, 'c');
    var kept = http::Socket { .. };
    let e = http::serve_epoll(cfg, St { .. }) { ev, st, out => handle(ev, st, out, ports, large, kept); };
    http::hangup(kept);
    http::report(e);
}

thread_fn ring_worker(cfg: http::Config, ports: Ports) {
    var large: u8[>..] = [];
    large.resize(LARGE, 'c');
    var kept = http::Socket { .. };
    let e = http::serve(cfg, St { .. }) { ev, st, out => handle(ev, st, out, ports, large, kept); };
    http::hangup(kept);
    http::report(e);
}

// A request to the loop at address: its status line and body.
fn get(address: const u8[:], path: const u8[:]) -> u8[>..] {
    var s = http::Socket { .. };
    for i in 500 {
        let c, e = http::connect(address, 0, 1000);
        if e.code == 0 { s = c; break; }
        sleep_ms(10);
    }
    assert(s.fd >= 0);
    var req: u8[>..] = [];
    format(req, "GET ", path, " HTTP/1.1\r\nHost: test\r\nConnection: close\r\n\r\n");
    assert(http::send_all(s, req, 5000).code == 0);
    var got: u8[>..]  = [];
    var buf: u8[4096] = [0; 4096];
    loop {
        let n = http::recv(s, buf, 10000);
        assert(n >= 0);
        if n == 0 { break; }
        got.append(buf[..n]);
    }
    http::hangup(s);
    let line = find(got, "\r\n");
    let head = find(got, "\r\n\r\n");
    assert(line > 0 && head >= line);
    var text: u8[>..] = [];
    format(text, got[..line], ": ", got[head + 4..]);
    return text;
}

fn on_epoll(address: const u8[:], h2_address: const u8[:], tell: i32) {
    // A socket still open would keep the backend from the next connection.
    for path in ["/ping", "/large", "/closes", "/refused", "/timeout", "/hangup", "/dropped", "/ping", "/answered", "/ping"] {
        check::say(str(path, ": ", get(address, path)));
    }
    check::say(str("/upgrade: ", tunnel(address)));
    check::say(str("/cut: ", cut(address)));
    check::say(str("/held: ", held(address)));
    check::say(str("/upload: ", upload(address)));
    check::say(str("/upload-held: ", upload_held(address, tell)));
    check::say(str("/ping: ", get(address, "/ping")));
    let h2_got = on_h2(h2_address, tell);
    check::say(h2_got[..h2_got.len - 1]);
}

// Reads from s until got holds want bytes after its head, or 10 s pass.
fn read_until(s: http::Socket, got: u8[>..]&, want: i64) {
    var buf: u8[256] = [0; 256];
    let until = http::deadline(10000);
    loop {
        let head = find(got, "\r\n\r\n");
        if head >= 0 && got.len - head - 4 >= want { return; }
        let left = until - http::net_clock_ms();
        if left <= 0 { return; }
        let n = http::recv(s, buf, left);
        if n <= 0 { return; }
        got.append(buf[..n]);
    }
}

// /upgrade, a tunnel: the client sends its request with the first payload
// behind it, which the loop holds while the handler waits for the backend,
// and which comes as BODY once the handler upgrades at the backend's answer.
// Then a second payload, after the 101. Each p comes back as pong.
fn tunnel(address: const u8[:]) -> u8[>..] {
    var s = http::Socket { .. };
    for i in 500 {
        let c, e = http::connect(address, 0, 1000);
        if e.code == 0 { s = c; break; }
        sleep_ms(10);
    }
    assert(s.fd >= 0);
    let req = "GET /upgrade HTTP/1.1\r\nHost: test\r\nConnection: Upgrade\r\nUpgrade: tunnel\r\n\r\npp";
    assert(http::send_all(s, req, 5000).code == 0);
    var got: u8[>..] = [];
    read_until(s, got, 8);
    assert(http::send_all(s, "p", 5000).code == 0);
    read_until(s, got, 12);
    http::hangup(s);
    let line = find(got, "\r\n");
    let head = find(got, "\r\n\r\n");
    var text: u8[>..] = [];
    if line < 0 || head < line { format(text, "no head: \"", got, "\""); }
    else { format(text, got[..line], ": ", got[head + 4..]); }
    return text;
}

// A connection to the loop at address, with req sent.
fn opened(address: const u8[:], req: const u8[:]) -> http::Socket {
    var s = http::Socket { .. };
    for i in 500 {
        let c, e = http::connect(address, 0, 1000);
        if e.code == 0 { s = c; break; }
        sleep_ms(10);
    }
    assert(s.fd >= 0);
    assert(http::send_all(s, req, 5000).code == 0);
    return s;
}

// /cut, on a connection the client keeps alive: what came before the close,
// or that none came within 3 s.
fn cut(address: const u8[:]) -> u8[>..] {
    let s = opened(address, "GET /cut HTTP/1.1\r\nHost: test\r\n\r\n");
    var got: u8[>..] = [];
    var buf: u8[256] = [0; 256];
    let until = http::deadline(3000);
    var closed = false;
    loop {
        let left = until - http::net_clock_ms();
        if left <= 0 { break; }
        let n = http::recv(s, buf, left);
        if n <= 0 {
            closed = n == 0;
            break;
        }
        got.append(buf[..n]);
    }
    http::hangup(s);
    let line = find(got, "\r\n");
    let head = find(got, "\r\n\r\n");
    var text: u8[>..] = [];
    if line < 0 || head < line { format(text, "no head: \"", got, "\""); }
    else {
        format(text, got[..line], ": ", got[head + 4..], ", ", if closed { "closed" } else { "still open" });
    }
    return text;
}

// /upload: the start of a body far longer than a read buffer, and then
// nothing, while the response comes.
fn upload(address: const u8[:]) -> u8[>..] {
    let s = opened(address, "POST /upload HTTP/1.1\r\nHost: test\r\nContent-Length: 100000\r\n\r\nxxxx");
    var got: u8[>..] = [];
    read_until(s, got, "heard during the upload".len);
    http::hangup(s);
    let line = find(got, "\r\n");
    let head = find(got, "\r\n\r\n");
    var text: u8[>..] = [];
    if line < 0 || head < line { format(text, "no head: \"", got, "\""); }
    else { format(text, got[..line], ": ", got[head + 4..]); }
    return text;
}

// Waits for the backend's word on port tell that the handler holds the body,
// runs SEND, which sends the rest of it, and, once the loop has had time to
// read that, has the backend answer.
fn after_hold<SEND>(tell: i32) {
    let t, e = http::connect("127.0.0.1", tell, 5000);
    assert(e.code == 0);
    var buf: u8[8] = [0; 8];
    assert(http::recv(t, buf, 10000) == 1);
    SEND();
    sleep_ms(100);
    assert(http::send_all(t, "g", 5000).code == 0);
    http::hangup(t);
}

// /upload-held: 4 bytes of a, sent with the head, then 20000 of b once the
// handler holds the body, more than a read buffer, so that the body comes in
// pieces.
fn upload_held(address: const u8[:], tell: i32) -> u8[>..] {
    let s = opened(address, "POST /upload-held HTTP/1.1\r\nHost: test\r\nConnection: close\r\nContent-Length: 20004\r\n\r\naaaa");
    var rest: u8[>..] = [];
    rest.resize(20000, 'b');
    after_hold(tell) { assert(http::send_all(s, rest, 5000).code == 0); };
    var got: u8[>..]  = [];
    var buf: u8[4096] = [0; 4096];
    loop {
        let n = http::recv(s, buf, 10000);
        if n <= 0 { break; }
        got.append(buf[..n]);
    }
    http::hangup(s);
    let line = find(got, "\r\n");
    let head = find(got, "\r\n\r\n");
    var text: u8[>..] = [];
    if line < 0 || head < line { format(text, "no head: \"", got, "\""); }
    else { format(text, got[..line], ": ", got[head + 4..]); }
    return text;
}

// /held: a piece sent while the handler waits with the bytes held comes
// after the wait's T.
fn held(address: const u8[:]) -> u8[>..] {
    let s = opened(address, "GET /held HTTP/1.1\r\nHost: test\r\nConnection: Upgrade\r\nUpgrade: held\r\n\r\n");
    var got: u8[>..] = [];
    read_until(s, got, 0);
    assert(http::send_all(s, "a", 5000).code == 0);
    read_until(s, got, 3);
    assert(http::send_all(s, "b", 5000).code == 0);
    read_until(s, got, 7);
    http::hangup(s);
    let line = find(got, "\r\n");
    let head = find(got, "\r\n\r\n");
    var text: u8[>..] = [];
    if line < 0 || head < line { format(text, "no head: \"", got, "\""); }
    else { format(text, got[..line], ": ", got[head + 4..]); }
    return text;
}

// serve's routes on the loop at address, which label names.
fn on_ring(label: const u8[:], address: const u8[:], h2_address: const u8[:], tell: i32) {
    for path in ["/ping", "/large", "/closes", "/refused", "/timeout", "/stale", "/hangup", "/dropped", "/ping", "/answered",
                 "/ping"] {
        check::say(str(label, " ", path, ": ", get(address, path)));
    }
    check::say(str(label, " /upgrade: ", tunnel(address)));
    check::say(str(label, " /cut: ", cut(address)));
    check::say(str(label, " /held: ", held(address)));
    check::say(str(label, " /upload: ", upload(address)));
    check::say(str(label, " /upload-held: ", upload_held(address, tell)));
    let got = on_h2(h2_address, tell);
    check::say(str(label, " h2: ", got == H2_WANT));
    if got != H2_WANT { check::say(str(got)); }
}

// An h2c connection to the loop at address, its preface and SETTINGS sent.
fn h2_open(address: const u8[:]) -> http::Socket {
    var s = http::Socket { .. };
    for i in 500 {
        let c, e = http::connect(address, 0, 1000);
        if e.code == 0 { s = c; break; }
        sleep_ms(10);
    }
    assert(s.fd >= 0);
    var out: u8[>..] = [];
    out.append(http::H2_PREFACE);
    http::h2_write_settings(out, http::H2Settings { .. });
    assert(http::send_all(s, out, 5000).code == 0);
    return s;
}

// Requests path on stream id; a body follows unless end.
fn h2_get(s: http::Socket, enc: http::HpackTable&, id: i64, path: const u8[:], end: bool = true) {
    var fb: u8[>..] = [];
    http::hpack_encode(enc, fb, ":method", if end { "GET" } else { "POST" });
    http::hpack_encode(enc, fb, ":scheme", "http");
    http::hpack_encode(enc, fb, ":path", path);
    http::hpack_encode(enc, fb, ":authority", "test");
    var out: u8[>..] = [];
    http::h2_write_headers(out, id, fb, end);
    assert(http::send_all(s, out, 5000).code == 0);
}

fn h2_body(s: http::Socket, id: i64, n: i64, end: bool, fill: u8 = 'b') {
    var piece: u8[>..] = [];
    piece.resize(n, fill);
    var out: u8[>..] = [];
    http::h2_write_data(out, id, piece, end);
    assert(http::send_all(s, out, 5000).code == 0);
}

// The :status of stream id's response, decoded with dec, which must have
// read every field block before it.
fn h2_status(s: http::Socket, dec: http::HpackTable&, pending: u8[>..]&, id: i64) -> u8[>..] {
    var buf:    u8[4096] = [0; 4096];
    var status: u8[>..]  = [];
    loop {
        let fr, size, err = http::h2_parse(pending, http::H2_MAX_FRAME_SIZE);
        if size > 0 {
            let mine = fr.kind == http::H2_HEADERS && fr.stream == id;
            if mine {
                var scratch: u8[>..] = [];
                assert(http::hpack_decode(dec, fr.data, scratch) { n, v =>
                    if n == ":status" { status.append(v); }
                });
            }
            let rest = pending.len - size;
            for i in rest { pending[i] = pending[size + i]; }
            pending.resize(rest, 0);
            if mine { return status; }
            continue;
        }
        let n = http::recv(s, buf, 10000);
        assert(n > 0);
        pending.append(buf[..n]);
    }
}

// The error code of the RST_STREAM that ends stream id, or -1 if none comes
// within 5 s.
fn h2_reset_code(s: http::Socket, pending: u8[>..]&, id: i64) -> i64 {
    var buf: u8[4096] = [0; 4096];
    let until = http::deadline(5000);
    loop {
        let fr, size, err = http::h2_parse(pending, http::H2_MAX_FRAME_SIZE);
        if size > 0 {
            let code: i64 = if fr.kind == http::H2_RST_STREAM && fr.stream == id { fr.error as i64 } else { -1 };
            let rest = pending.len - size;
            for i in rest { pending[i] = pending[size + i]; }
            pending.resize(rest, 0);
            if code >= 0 { return code; }
            continue;
        }
        let left = until - http::net_clock_ms();
        if left <= 0 { return -1; }
        let n = http::recv(s, buf, left);
        if n <= 0 { return -1; }
        pending.append(buf[..n]);
    }
}

// The payload of stream id's next DATA frame, and whether it ended the
// stream. Other frames are passed over, and the server's SETTINGS
// acknowledged.
fn h2_data(s: http::Socket, pending: u8[>..]&, id: i64) -> u8[>..], bool {
    var buf: u8[4096] = [0; 4096];
    loop {
        let fr, size, err = http::h2_parse(pending, http::H2_MAX_FRAME_SIZE);
        if size > 0 {
            let mine = fr.kind == http::H2_DATA && fr.stream == id;
            var got: u8[>..] = [];
            if mine { got.append(fr.data); }
            let end = fr.flags & http::H2_END_STREAM != 0;
            let ack = fr.kind == http::H2_SETTINGS && fr.flags & http::H2_ACK == 0;
            let rest = pending.len - size;
            for i in rest { pending[i] = pending[size + i]; }
            pending.resize(rest, 0);
            if ack {
                var a: u8[>..] = [];
                http::h2_write_settings_ack(a);
                assert(http::send_all(s, a, 5000).code == 0);
            }
            if mine { return got, end; }
            continue;
        }
        let n = http::recv(s, buf, 10000);
        assert(n > 0);
        pending.append(buf[..n]);
    }
}

// Over h2c, on one connection: a stream reset while it waits, one answered
// in the call that waited, each followed by a /ping, which the backend
// serves only once it has seen the stream's socket closed. Each stream's
// path and body, a line each.
fn on_h2(address: const u8[:], tell: i32) -> u8[>..] {
    let s = h2_open(address);
    var enc = http::hpack_table();
    var pending: u8[>..] = [];
    h2_get(s, enc, 1, "/reset");
    let part, ended = h2_data(s, pending, 1);
    if !ended {
        var rst: u8[>..] = [];
        http::h2_write_rst_stream(rst, 1, http::H2_CANCEL);
        assert(http::send_all(s, rst, 5000).code == 0);
    }
    var lines: u8[>..] = [];
    format(lines, "h2 /reset: ", part, "\n");
    h2_whole(s, enc, pending, 3, "/ping", lines);
    h2_whole(s, enc, pending, 5, "/answered", lines);
    h2_whole(s, enc, pending, 7, "/ping", lines);
    http::hangup(s);
    // A body past H2_MAX_BODY, its last piece sent while the handler waits:
    // 413 closes the stream, on a connection of its own, so the decoder
    // reads its field block first. The first piece is too long to gather,
    // so the handler is called before it.
    let b = h2_open(address);
    var benc = http::hpack_table();
    var bdec = http::hpack_table();
    var bpending: u8[>..] = [];
    h2_get(b, benc, 1, "/big", false);
    h2_body(b, 1, H2_MAX_BODY / 2 + 1000, false);
    sleep_ms(100);
    h2_body(b, 1, H2_MAX_BODY / 2, true);
    format(lines, "h2 /big: ", h2_status(b, bdec, bpending, 1), "\n");
    h2_whole(b, benc, bpending, 3, "/ping", lines);
    http::hangup(b);
    // /upload: a first piece too long to gather, and then nothing, while the
    // response comes.
    let u = h2_open(address);
    var uenc = http::hpack_table();
    var udec = http::hpack_table();
    var upending: u8[>..] = [];
    h2_get(u, uenc, 1, "/upload", false);
    h2_body(u, 1, 9000, false);
    format(lines, "h2 /upload: ", h2_status(u, udec, upending, 1), "\n");
    http::hangup(u);
    // /open-big: a body past H2_MAX_BODY once the response has begun can't
    // get 413, so the stream is reset.
    let o = h2_open(address);
    var oenc = http::hpack_table();
    var opending: u8[>..] = [];
    h2_get(o, oenc, 1, "/open-big", false);
    h2_body(o, 1, H2_MAX_BODY / 2 + 1000, false);
    h2_body(o, 1, H2_MAX_BODY / 2, false);
    format(lines, "h2 /open-big: reset ", h2_reset_code(o, opending, 1), "\n");
    http::hangup(o);
    // /upload-held: 9000 bytes of a, too many to gather, then 1000 of b and
    // the end once the handler holds the body.
    let hh = h2_open(address);
    var henc = http::hpack_table();
    var hdec = http::hpack_table();
    var hpending: u8[>..] = [];
    h2_get(hh, henc, 1, "/upload-held", false);
    h2_body(hh, 1, 9000, false, 'a');
    after_hold(tell) { h2_body(hh, 1, 1000, true); };
    format(lines, "h2 /upload-held: ", h2_status(hh, hdec, hpending, 1), " ");
    loop {
        let got, end = h2_data(hh, hpending, 1);
        lines.append(got);
        if end { break; }
    }
    lines.append("\n");
    http::hangup(hh);
    return lines;
}

// Requests path on stream id, and adds a line of its body to lines.
fn h2_whole(s: http::Socket, enc: http::HpackTable&, pending: u8[>..]&, id: i64, path: const u8[:],
            lines: u8[>..]&) {
    h2_get(s, enc, id, path);
    var body: u8[>..] = [];
    loop {
        let got, end = h2_data(s, pending, id);
        body.append(got);
        if end { break; }
    }
    format(lines, "h2 ", path, ": ", body, "\n");
}

let H2_WANT = "h2 /reset: waiting\nh2 /ping: pongpong\nh2 /answered: answered\nh2 /ping: pongpong\nh2 /big: 413\nh2 /ping: pongpong\nh2 /upload: 200\nh2 /open-big: reset 8\nh2 /upload-held: 200 10000 bytes in order, 0 pieces while held\n";

// The h2c listeners' Config.max_body, above the 8192 bytes of a body they
// gather before the handler's REQUEST.
let H2_MAX_BODY = 16384;

// A loop's clients, in their order, with a backend and workers of its own: of
// serve_epoll, serve, or serve's emulated ring.
thread_fn side(kind: i64, lfd: i32, port: i32, tell: i32, tell_port: i32, refused: i32, full: i32) {
    let ports = Ports { backend: port, refused: refused, full: full };
    let b = thread_spawn(backend, 2 * kind + 1, lfd, tell);
    let address = unix_address(["epoll.sock", "ring.sock", "emu.sock"][kind]);
    let h2_address = unix_address(["epoll_h2.sock", "ring_h2.sock", "emu_h2.sock"][kind]);
    let cfg = http::Config { address: address, emulate_ring: kind == 2, workers: 1, mail_slots: 16, max_waiting: 16, .. };
    let h2_cfg = http::Config { address: h2_address, emulate_ring: kind == 2, h2c: true, workers: 1, mail_slots: 16,
                                max_waiting: 16, max_body: H2_MAX_BODY, .. };
    if kind == 0 {
        let w = thread_spawn(worker, cfg, ports);
        let w2 = thread_spawn(worker, h2_cfg, ports);
        on_epoll(address, h2_address, tell_port);
        check::said(2 * kind);
        thread_wait(w);
        thread_wait(w2);
    } else {
        // serve's ring, io_uring where it can run, then the emulation, which is
        // macOS's ring, and Linux's where io_uring is blocked.
        let w = thread_spawn(ring_worker, cfg, ports);
        let w2 = thread_spawn(ring_worker, h2_cfg, ports);
        on_ring(["", "serve", "emulated"][kind], address, h2_address, tell_port);
        check::said(2 * kind);
        thread_wait(w);
        thread_wait(w2);
    }
    thread_wait(b);
}

fn main() {
    var lfds:       i32[..3] = [];
    var ports:      i32[..3] = [];
    var tells:      i32[..3] = [];
    var tell_ports: i32[..3] = [];
    for k in 3 {
        let lfd, port = listener(16);
        let tell, tell_port = listener(1);
        lfds.push(lfd);
        ports.push(port);
        tells.push(tell);
        tell_ports.push(tell_port);
    }
    let full, full_port = listener(1);
    var fillers: http::Socket[>..] = [];
    for i in 8 {
        let f, fe = http::connect_start("127.0.0.1", full_port);
        assert(fe.code == 0);
        fillers.push(f);
    }
    // After the others, so that none can take its port.
    let gone, gone_port = listener(1);
    http::net_close(gone);
    // Every loop's clients at once.
    var ids: i64[>..] = [];
    for k in 3 { ids.push(thread_spawn(side, k, lfds[k], ports[k], tells[k], tell_ports[k], gone_port, full_port)); }
    // A backend says its own once it's told to end.
    for k in 3 { check::await_said(); }
    http::stop();
    for k in 3 {
        var q, e = http::connect("127.0.0.1", ports[k], 5000);
        assert(e.code == 0);
        assert(http::send_all(q, "q", 5000).code == 0);
        http::hangup(q);
    }
    check::print_said(["serve_epoll", "serve_epoll's backend", "serve", "serve's backend", "serve, emulated", "the emulated ring's backend"]);
    for id in ids { thread_wait(id); }
    for i in fillers.len { http::hangup(fillers[i]); }
    http::net_close(full);
}
