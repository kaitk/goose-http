// What the tests under test/ that import the http package share. They
// declare test/ as a package, `import check from "../";`, since a program's
// own imports resolve below its root file's directory.
namespace check;
import std;
import http from "../";

// common_fields's, for Config.server's default.
let COMMON = "Server: goose\r\nDate: Sat, 10 Oct 2026 12:00:00 GMT\r\n";

// Prints both and fails when got isn't want.
fn same(got: const u8[:], want: const u8[:]) {
    if got != want {
        print("got:\n", got, "\nwant:\n", want);
        assert(false);
    }
}

// The first of n ports in a row that nothing listens on, for a test's server,
// below the ephemeral ports (32768 up), where another test's client blocks the
// bind. A server listens with SO_REUSEPORT, so two tests that the runner runs
// at once, or two runs, could each listen on one port and answer the other's
// clients: a listener without it fails to bind where one is. Nothing holds the
// ports from then until the test listens, so the runner gives each test it runs
// at once ports of its own, TEST_PORTS ("20000 400", the first and how many).
fn ports(n: i32) -> i32 {
    let a, ok = http::address("127.0.0.1");
    assert(ok);
    var first: i64     = 20000;
    var count: i64     = 9000;
    var given: u8[>..] = [];
    if env("TEST_PORTS", given) {
        let at = find(given, " ");
        let f, whole = parse_int(given[..at]);
        let c, many = parse_int(given[at + 1..]);
        assert(whole && many);
        first = f;
        count = c;
    }
    for tries in 1000 {
        let p = (first + (random_seed() >> 1) as i64 % (count - n)) as i32;
        var free = true;
        for i in n {
            let fd = http::net_listen(a.ip, p + i, 1, 0);
            if fd < 0 {
                free = false;
                break;
            }
            http::net_close(fd);
            if on_windows() { continue; }
            let udp = http::net_udp_open(a.ip, p + i, 0);
            if udp < 0 {
                free = false;
                break;
            }
            http::net_close(udp);
        }
        if free { return p; }
    }
    assert(false);
    return 0;
}

// Whether this is Windows, whose IOCP takes one listener a loop, with no TLS,
// and which has neither serve_epoll nor the emulated ring. Its plaintext port
// serves h2 by prior knowledge too.
fn on_windows() -> bool { return http::ring_listeners() == 1; }

// The loops a test runs on, by what it calls serve_epoll (0), serve's ring (1),
// and the emulated ring (2). The runner leaves the others' parts out of the
// golden file on Windows, where a line of the loop's name begins each.
fn loops() -> i64[..3] {
    var all: i64[..3] = [];
    if on_windows() { all.push(1); } else { for k in 3 { all.push(k); } }
    return all;
}

// What a thread of a test's says, to be printed in the threads' order.
struct Said { by: i64, text: u8[..8192] }

// This thread's lines so far.
var lines: u8[..8192] = [];

fn say(line: const u8[:]) {
    lines.append(line);
    lines.append("\n");
}

// Gives main the lines of this thread, its by-th, which says no more.
fn said(by: i64) {
    qput(Said { by: by, text: lines });
    lines.clear();
}

// Those that main has had.
var all: Said[>..] = [];

// Waits for one thread more to be through (said).
fn await_said() { all.push(qget<Said>()); }

// Waits for a thread of each name to be through, and prints its lines under it.
fn print_said(names: const u8[:][:]) {
    while all.len < names.len { await_said(); }
    for name, i in names {
        print(name);
        for &s in all { if s.by == i { print(s.text[..max(s.text.len - 1, 0)]); } }
    }
}

// Sleeps ms, and on Windows until its clock, which moves every 15.6 ms, has
// moved, so that the loop takes two clients at times of their own.
fn apart(ms: i64) { sleep_ms(if on_windows() { 40 } else { ms }); }

// The status parse gives text.
fn status(text: const u8[:]) -> i32 {
    let r, s = http::parse(text);
    return s;
}

fn expect(text: const u8[:], want: i32) {
    let got = status(text);
    if got != want {
        print("parse of '", text, "': got ", got, ", want ", want);
        assert(false);
    }
}

// The head of a request for /x with the field lines fields, parsed from buf,
// which it fills.
fn request(method: const u8[:], fields: const u8[:], buf: u8[>..]&) -> http::Request {
    buf.clear();
    buf.append(method);
    buf.append(" /x HTTP/1.1\r\nHost: x\r\n");
    buf.append(fields);
    buf.append("\r\n");
    let r, s = http::parse(buf);
    assert(s == 200);
    return r;
}

// http::answer's DISCARDED for tests that drop no body, or don't script it:
// output goes on.
fn go_on(used: bool) -> bool { true }
