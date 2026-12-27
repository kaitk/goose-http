// serve_epoll loses an event that comes while a response's bytes before its
// file, or the file, wait for a client that doesn't read
// (docs/known-issues.md). The lost event's wait is given back as at a
// return: with max_waiting = 1, another exchange's later then finds the
// timer free, and the lost wait's later_reply address is stale. An exchange
// that dropped its upload (drop_input) gets MORE once the file has gone,
// with no BODY or END. Windows lacks serve_epoll.
import std;
import http from "../../";
import check from "../";

let MIB: i64 = 1048576;
let NAME = "test_file_wait_lost.tmp";

// later_reply's address of the exchange whose wake was lost.
var old_reply = http::MailAddress { .. };
// Whether /a/drop's handler was called with BODY or END.
var body_came = false;

// An exchange's st: 1 for /a, which hands over a file and waits; 2 for /b,
// which waits too, and 3 for a /b that found /a's reply address live.
fn said(st: i64) -> const u8[:] { if st == 3 { ", and the old reply address is live" } else { "" } }

fn handle(ev: http::Event, st: i64&, out: http::Reply) {
    if ev.kind == http::REQUEST && starts_with(ev.req.target, "/a") {
        st = 1;
        if ev.req.target == "/a/drop" { http::drop_input(out); }
        let f, status = http::open_file(NAME);
        assert(status == 200);
        let prefix = ev.req.target == "/a/prefix";
        let before = if prefix { 16 * MIB } else { 0 };
        http::begin(out, 200, before + f.size);
        if prefix {
            var bytes: u8[>..] = [];
            bytes.resize(before, 'p');
            http::send(out, bytes);
        }
        var file = http::FileBody { fd: f.fd, off: 0, left: f.size };
        assert(!http::send_file(out, file));
        if ev.req.target == "/a/reply" {
            old_reply = http::later_reply(out, 60000);
        } else {
            http::later(out, 60000);
        }
        assert(out.stream.waiting);
        // A wake for the exchange's own address, which comes while the
        // client doesn't read.
        assert(http::mail_send(out.stream.later, 1, "wake") == http::SENT);
    } else if ev.kind == http::REQUEST {
        let live = old_reply.key != 0 && http::mail_send(old_reply, 2, "late") != http::STALE;
        st = if live { 3 } else { 2 };
        http::later(out, 20);
        if !out.stream.waiting { http::respond(out, 200, "text/plain", str("no room", said(st))); }
    } else if st >= 2 && ev.kind == http::TIMEOUT {
        http::respond(out, 200, "text/plain", str("room", said(st)));
    } else if st == 1 && (ev.kind == http::BODY || ev.kind == http::END) {
        body_came = true;
    } else if st == 1 {
        http::end(out);
    }
}

thread_fn on_epoll(cfg: http::Config) {
    let e = http::serve_epoll(cfg, 0 as i64) { ev, st, out => handle(ev, st, out); };
    if e.code != 0 { http::report(e); }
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

// s's response's body, read to the end, for a size of -1; otherwise
// "whole" once size bytes of body have come, or how far it got.
fn read(s: http::Socket&, size: i64) -> u8[>..] {
    var got: u8[>..]   = [];
    var buf: u8[65536] = [0; 65536];
    var head = -1;
    let until = http::net_clock_ms() + 10000;
    while http::net_clock_ms() < until && (head < 0 || size < 0 || got.len < head + size) {
        let n = http::recv(s, buf, 1000);
        if n == -http::EAGAIN || n == -http::ETIMEDOUT || n == -http::EINTR { continue; }
        if n <= 0 { break; }
        got.append(buf[..n]);
        if head < 0 && find(got, "\r\n\r\n") >= 0 { head = find(got, "\r\n\r\n") + 4; }
    }
    guard head > 0 else { return str(got.len, " bytes"); }
    if size < 0 { return str(got[head..]); }
    return if got.len == head + size { str("whole") } else { str(got.len, " bytes") };
}

// Asks a worker of its own, on port, for target, and returns its thread.
fn run(port: i32, target: const u8[:], size: i64) -> i64 {
    let cfg = http::Config { address: "127.0.0.1", port: port, workers: 1, mail_slots: 8, max_waiting: 1, .. };
    let w = thread_spawn(on_epoll, cfg);
    old_reply = http::MailAddress { .. };
    body_came = false;
    var a = dial(port);
    if target == "/a/drop" {
        // An upload of 1 MiB, of which the first 64 KiB come.
        var upload: u8[>..] = [];
        upload.append(str("POST ", target, " HTTP/1.1\r\nHost: x\r\nContent-Length: ", MIB, "\r\n\r\n"));
        upload.resize(upload.len + 65536, 'u');
        assert(http::send_all(a, upload, 1000).code == 0);
    } else {
        assert(http::send_all(a, str("GET ", target, " HTTP/1.1\r\nHost: x\r\n\r\n"), 1000).code == 0);
    }
    // The file waits, and the wake comes and is lost.
    sleep_ms(300);
    var b = dial(port);
    assert(http::send_all(b, "GET /b HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", 1000).code == 0);
    let other = read(b, -1);
    let whole = read(a, size);
    print(target, ": another wait: ", other, "; the file: ", whole, if body_came { "; BODY or END came" } else { "" });
    http::hangup(a);
    http::hangup(b);
    return w;
}

fn main() {
    var data: u8[>..] = [];
    data.resize(16 * MIB, 'f');
    assert(write_file(NAME, data));
    defer assert(delete_file(NAME));
    let port = check::ports(4);
    let w = [
        run(port, "/a/prefix", 32 * MIB),
        run(port + 1, "/a/file", 16 * MIB),
        run(port + 2, "/a/reply", 16 * MIB),
        run(port + 3, "/a/drop", 16 * MIB),
    ];
    http::stop();
    for t in w { thread_wait(t); }
}
