// A proxy on serve_epoll's loop and serve's, with Config.emulate_ring too:
// each request goes to a backend thread in the program over connect_start and
// wait_socket, and the backend's response comes back through
// http::ResponseReader, streamed to the client as it arrives: a length, a
// chunked body with trailers, an interim head, a backend that closes
// mid-body, with a length or chunked, which http::cut passes on as a close
// mid-body, one that closes before its head, and one whose body ends with
// the connection. A reusable connection waits in a pool of one per worker,
// checked before reuse with a recv that must give -EAGAIN, so the one the
// backend closed after /bye is replaced. The client reads the proxy's
// responses with a ResponseReader too.
import std;
import http from "../../";
import http.response;

fn unix_address(name: const u8[:]) -> u8[>..] {
    var dir: u8[>..] = [];
    var a:   u8[>..] = [];
    if env("TMPDIR", dir) && dir.len > 0 { format(a, "unix:", dir, "/", name); }
    else { format(a, "unix:", name); }
    return a;
}

fn send_text(fd: i32, text: const u8[:]) {
    var at = 0;
    while at < text.len {
        let n = http::net_send(fd, text[at..]);
        assert(n > 0);
        at += n;
    }
}

// The backend, blocking, one connection after another, each request on it
// answered by its path, the count of requests on the connection in /length's
// body. A request that starts with q ends it.
thread_fn backend(lfd: i32) {
    var buf: u8[>..] = [];
    buf.resize(4096, 0);
    loop {
        let fd = http::net_accept(lfd, 0);
        assert(fd >= 0);
        var quit = false;
        var count = 0;
        var head: u8[>..] = [];
        loop {
            let n = http::net_recv(fd, buf);
            if n <= 0 { break; }
            head.append(buf[..n]);
            if head[0] == 'q' { quit = true; break; }
            guard find(head, "\r\n\r\n") >= 0 else { continue; }
            let path = head[4..find(head, " HTTP/")];
            count++;
            var open = true;
            if path == "/length" {
                var body: u8[>..] = [];
                format(body, "hello ", count);
                var text: u8[>..] = [];
                format(text, "HTTP/1.1 200 OK\r\nContent-Length: ", body.len, "\r\n\r\n", body);
                send_text(fd, text);
            } else if path == "/chunked" {
                send_text(fd, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n");
                sleep_ms(20);
                send_text(fd, "6\r\n world\r\n");
                sleep_ms(20);
                send_text(fd, "0\r\nX-T: 1\r\n\r\n");
            } else if path == "/interim" {
                send_text(fd, "HTTP/1.1 103 Early Hints\r\nLink: </a.css>\r\n\r\n");
                sleep_ms(20);
                send_text(fd, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
            } else if path == "/bye" {
                send_text(fd, "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nbye");
                open = false;
            } else if path == "/early" {
                send_text(fd, "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npartial");
                open = false;
            } else if path == "/early-chunked" {
                send_text(fd, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n7\r\npartial\r\n");
                open = false;
            } else if path == "/until" {
                send_text(fd, "HTTP/1.1 200 OK\r\n\r\nuntil the close");
                open = false;
            } else {
                open = false;
            }
            head.clear();
            guard open else { break; }
        }
        http::net_close(fd);
        if quit { break; }
    }
    http::net_close(lfd);
}

// A request's state: its backend socket, and the response read so far, of
// which held[..used] is read.
struct St {
    s:          http::Socket         = http::Socket { .. },
    connecting: bool                 = false,
    reused:     bool                 = false,
    begun:      bool                 = false,
    interim:    i64                  = 0,
    path:       u8[..32]             = [],
    rr:         http::ResponseReader = http::ResponseReader { .. },
    held:       u8[..16384]          = [],
    used:       i64                  = 0,
}

// pool is the worker's one idle backend connection.
fn handle(ev: http::Event, st: St&, out: http::Reply, port: i32, pool: http::Socket&) {
    if ev.kind == http::REQUEST {
        let path = http::path_of(ev.req.target);
        guard path.len <= st.path.cap else { http::respond(out, 404, "text/plain", ""); return; }
        st.path.append(path);
        if pool.fd >= 0 {
            // An idle connection is reused only while it has nothing to read:
            // a byte, or its close, would come before any response to ours.
            var probe: u8[1] = [0];
            if http::recv(pool, probe) == -http::EAGAIN {
                st.s = pool;
                st.reused = true;
                pool = http::Socket { .. };
            } else {
                http::hangup(pool);
            }
        }
        if st.s.fd >= 0 {
            ask(st, out);
            return;
        }
        let s, e = http::connect_start("127.0.0.1", port);
        guard e.code == 0 else { http::respond(out, 502, "text/plain", "connect"); return; }
        st.s = s;
        st.connecting = true;
        http::wait_socket(out, st.s, http::WRITABLE, 5000);
        return;
    }
    if ev.kind == http::CLOSED {
        http::hangup(st.s);
        return;
    }
    if ev.kind == http::TIMEOUT {
        failed(st, out, "timed out");
        return;
    }
    guard ev.kind == http::WAKE && ev.tag == http::SOCKET_READY else { return; }
    if st.connecting {
        let c = http::connected(st.s);
        if c.code == http::EINPROGRESS {
            http::wait_socket(out, st.s, http::WRITABLE, 5000);
            return;
        }
        guard c.code == 0 else { failed(st, out, "connect"); return; }
        st.connecting = false;
        ask(st, out);
        return;
    }
    relay(st, out, pool);
}

// Sends the request, which the socket takes whole, and waits for the answer.
fn ask(st: St&, out: http::Reply) {
    var req: u8[..64] = [];
    format(req, "GET ", st.path, " HTTP/1.1\r\nHost: backend\r\n\r\n");
    assert(http::send(st.s, req) == req.len);
    http::wait_socket(out, st.s, http::READABLE, 5000);
}

// Passes on what the backend has sent, and waits for more until its
// response ends.
fn relay(st: St&, out: http::Reply, pool: http::Socket&) {
    loop {
        var p = http::read_part(st.rr, st.held[st.used..]);
        st.used += p.used;
        if p.kind == http::RESPONSE_MORE {
            // The bytes not used yet move to the front, and more go after them.
            let rest = st.held.len - st.used;
            st.held[..rest].move_from(st.held[st.used..]);
            st.held.resize(rest);
            st.used = 0;
            var buf: u8[4096] = [0; 4096];
            let n = http::recv(st.s, buf[..min(buf.len, st.held.cap - st.held.len)]);
            if n == -http::EAGAIN {
                http::wait_socket(out, st.s, http::READABLE, 5000);
                return;
            }
            if n > 0 {
                st.held.append(buf[..n]);
                continue;
            }
            guard n == 0 else { failed(st, out, "recv"); return; }
            p = http::read_closed(st.rr);
        }
        if p.kind == http::RESPONSE_INTERIM {
            st.interim++;
        } else if p.kind == http::RESPONSE_HEAD {
            http::begin(out, st.rr.status as i32, st.rr.length);
            var n: u8[..8] = [];
            format(n, st.interim);
            http::field(out, "X-Interim", n);
            http::field(out, "X-Reused", if st.reused { "yes" } else { "no" });
            st.begun = true;
        } else if p.kind == http::RESPONSE_BODY {
            http::send(out, p.data);
        } else if p.kind == http::RESPONSE_END {
            http::end(out, p.data);
            if st.rr.keep_alive {
                http::hangup(pool);
                pool = st.s;
                st.s = http::Socket { .. };
            }
            http::hangup(st.s);
            return;
        } else {
            failed(st, out, st.rr.error);
            return;
        }
    }
}

// Ends the exchange for a backend that failed: 502, or, once the response
// has begun, a cut, so the client sees it short, chunked or not.
fn failed(st: St&, out: http::Reply, why: const u8[:]) {
    http::hangup(st.s);
    if st.begun { http::cut(out); }
    else { http::respond(out, 502, "text/plain", why); }
}

thread_fn epoll_worker(cfg: http::Config, port: i32) {
    var pool = http::Socket { .. };
    let e = http::serve_epoll(cfg, St { .. }) { ev, st, out => handle(ev, st, out, port, pool); };
    http::hangup(pool);
    http::report(e);
}

thread_fn ring_worker(cfg: http::Config, port: i32) {
    var pool = http::Socket { .. };
    let e = http::serve(cfg, St { .. }) { ev, st, out => handle(ev, st, out, port, pool); };
    http::hangup(pool);
    http::report(e);
}

// A request to the proxy at address, and what its response was, read with a
// ResponseReader.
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
    var text: u8[>..] = [];
    var body: u8[>..] = [];
    var held: u8[>..] = [];
    var used = 0;
    var rr = http::ResponseReader { .. };
    var buf: u8[4096] = [0; 4096];
    loop {
        var p = http::read_part(rr, held[used..]);
        used += p.used;
        if p.kind == http::RESPONSE_MORE {
            let n = http::recv(s, buf, 10000);
            if n > 0 {
                held.append(buf[..n]);
                continue;
            }
            p = http::read_closed(rr);
        }
        if p.kind == http::RESPONSE_HEAD {
            let interim, i = http::header(rr, "X-Interim");
            let reused, r = http::header(rr, "X-Reused");
            format(text, rr.status, if rr.length >= 0 { " length" } else { " chunked" }, ", interim ", interim,
                   ", reused ", reused);
        } else if p.kind == http::RESPONSE_BODY {
            body.append(p.data);
        } else if p.kind == http::RESPONSE_END {
            format(text, ", [", body, "]");
            if p.data.len > 0 { format(text, ", trailers [", p.data[..p.data.len - 2], "]"); }
            break;
        } else if p.kind == http::RESPONSE_ERROR {
            format(text, ", [", body, "], ", rr.error);
            break;
        }
    }
    http::hangup(s);
    return text;
}

fn run(label: const u8[:], address: const u8[:]) {
    for path in ["/length", "/length", "/chunked", "/interim", "/bye", "/length", "/early", "/early-chunked", "/nothing",
                 "/until"] {
        print(label, " ", path, ": ", get(address, path));
        // The backend closes after /bye's response: the check before reuse
        // sees that close only once it has come, and a request sent before it
        // would meet a reset instead, which a proxy would retry.
        if path == "/bye" { sleep_ms(100); }
    }
}

fn main() {
    let a, ok = http::address("127.0.0.1");
    assert(ok);
    let lfd = http::net_listen(a.ip, 0, 16, 0);
    assert(lfd >= 0);
    let port = http::net_port(lfd);
    let b = thread_spawn(backend, lfd);
    let epoll = unix_address("proxy_epoll.sock");
    let ring = unix_address("proxy_ring.sock");
    let emu = unix_address("proxy_emu.sock");
    let w1 = thread_spawn(epoll_worker, http::Config { address: epoll, workers: 1, mail_slots: 16, max_waiting: 16, .. },
                          port);
    run("epoll", epoll);
    let w2 = thread_spawn(ring_worker, http::Config { address: ring, workers: 1, mail_slots: 16, max_waiting: 16, .. },
                          port);
    run("serve", ring);
    let w3 = thread_spawn(ring_worker, http::Config { address: emu, emulate_ring: true, workers: 1, mail_slots: 16,
                                                      max_waiting: 16, .. }, port);
    run("emulated", emu);
    http::stop();
    thread_wait(w1);
    thread_wait(w2);
    thread_wait(w3);
    var q, e = http::connect("127.0.0.1", port, 5000);
    assert(e.code == 0);
    assert(http::send_all(q, "q", 5000).code == 0);
    thread_wait(b);
    http::hangup(q);
}
