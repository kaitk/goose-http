// The records of sockets armed on serve's ring (net_arm, as wait_socket arms
// them), which the ring finds by the slot of their key: the table grown
// while records are reported and stale; many at once, and those disarmed
// then dropped; a wait after the spike; two sockets for one key; a disarm by
// slot beside keys of other slots on the same chain, an h3 listener's among
// them; an fd armed again under another slot; a socket readable after its
// disarm, armed again, and an fd closed and reused after a disarm; sockets
// hung up while armed, their fds reused or not, polling, one of two for a
// key, or reported, and armed again after its fd's arms ended every way; a
// hangup with nothing armed; a completion read after its slot's disarm, and one read
// after its socket is armed again; and a ring destroyed with records polling
// and reported. On io_uring, then on its emulation. Windows has no net_arm.
import std;
import http from "../../";

let TAG: u64 = 0xFFFFFFFA;
let N = 300;
let SLOT_BITS: u64 = 0xFFFFF00000000000;
let H3_KEY:    u64 = 0xFFFFFFFFFFFFFFF0;

fn key(slot: i64, n: i64) -> u64 { (slot as u64) << 44 | (n as u64) }

struct Pair { c: i32, s: i32 }

// A connected socket, c, whose peer s takes what the test sends.
fn pair(l: i32, port: i32) -> Pair {
    let c, e = http::connect("127.0.0.1", port, 1000);
    assert(e.code == 0);
    // Under load the connection can reach the queue after connect returns.
    http::net_poll(l, http::EPOLLIN, 1000);
    let s = http::net_accept(l, 0);
    assert(s >= 0);
    return Pair { c: c.fd, s: s };
}

fn poke(p: Pair) { assert(http::net_send(p.s, "x") == 1); }

fn close(p: Pair) {
    http::net_close(p.c);
    http::net_close(p.s);
}

// The keys of the socket completions that come until none has for ms, by the
// clock: a wait can return 0 early, once the events it took made no
// completion, as for a disarmed record's.
fn collect(r: i64, ms: i32) -> u64[>..] {
    var keys: u64[>..]              = [];
    var out:  http::Completion[>..] = [];
    out.resize(64, http::Completion { tag: 0, res: 0, buf: 0, more: false, send: false });
    var quiet = clock_ns() + ms as i64 * 1000000;
    loop {
        let left = (quiet - clock_ns()) / 1000;
        if left <= 0 { break; }
        let n = http::ring_wait(r, out, left as i32, 0);
        assert(n >= 0);
        for c in out[..n] {
            if c.tag == TAG {
                keys.push(http::ring_socket(r, c.buf));
                quiet = clock_ns() + ms as i64 * 1000000;
            }
        }
    }
    return keys;
}

// The keys in order, as the two rings report them in orders of their own.
fn show(name: const u8[:], got: const u64[:]) {
    var keys: u64[>..] = [];
    for k in got {
        keys.push(k);
        var i = keys.len - 1;
        while i > 0 && keys[i - 1] > keys[i] {
            let t = keys[i];
            keys[i] = keys[i - 1];
            keys[i - 1] = t;
            i--;
        }
    }
    var line: u8[>..] = [];
    format(line, name, ":");
    for k in keys { format(line, " ", k >> 44, "/", k & 0xFFFFFFFF); }
    print(line);
}

fn arm(p: Pair, k: u64) { assert(http::net_arm(p.c, http::EPOLLIN, k) == 0); }

fn hangup(fd: i32) {
    var s = http::Socket { fd: fd };
    http::hangup(s);
}

fn run(l: i32, port: i32, flags: i32) {
    let r = http::ring_create(256, 16, 4096, flags);
    assert(r > 0);
    http::ring_bind(r, TAG);

    // Many at once, half of them readable, the rest disarmed and then poked.
    var many: Pair[>..] = [];
    for i in N { many.push(pair(l, port)); }
    for i in N { arm(many[i], key(i, 1000 + i)); }
    for i in N { if i % 2 == 1 { poke(many[i]); } }
    let got = collect(r, 200);
    var seen: bool[>..] = [];
    seen.resize(N, false);
    var right = got.len == N / 2;
    for k in got {
        let i = (k >> 44) as i64;
        if i >= N || i % 2 == 0 || seen[i] || k != key(i, 1000 + i) { right = false; }
        else { seen[i] = true; }
    }
    print("many: ", got.len, " of ", N / 2, " readable reported, each its own key: ", right);
    for i in N { if i % 2 == 0 { http::ring_disarm(r, key(i, 1000 + i), ~0); } }
    for i in N { if i % 2 == 0 { poke(many[i]); } }
    show("disarmed, then poked", collect(r, 100));

    // After the spike, a socket ready at once reports the key it's armed for.
    arm(many[0], key(0, 7));
    arm(many[1], key(1, 7));
    show("after the spike", collect(r, 100));
    for p in many { close(p); }

    // Two sockets for one key: the first wakes it, and its disarm drops the
    // other.
    let a = pair(l, port);
    let b = pair(l, port);
    arm(a, key(7, 1));
    arm(b, key(7, 1));
    poke(a);
    show("two for one key", collect(r, 100));
    http::ring_disarm(r, key(7, 1), ~0);
    poke(b);
    show("the other, disarmed", collect(r, 100));
    close(a);
    close(b);

    // Keys of slot 9, two of them, beside slots that share its chain at
    // every size of the table, and an h3 listener's key in the top slot
    // beside slot 511's.
    var ps: Pair[>..] = [];
    for i in 6 { ps.push(pair(l, port)); }
    let keys: u64[6] = [key(9, 1), key(9, 2), key(9 + 512, 1), key(9 + 1024, 1), H3_KEY, key(511, 3)];
    for i in 6 { arm(ps[i], keys[i]); }
    http::ring_disarm(r, key(9, 5), SLOT_BITS);
    http::ring_disarm(r, key(511, 3), ~0);
    for p in ps { poke(p); }
    show("slot 9 and 511 disarmed", collect(r, 100));
    for p in ps { close(p); }

    // An fd armed again under another slot moves to that slot's chain: the
    // old slot's disarm leaves it. io_uring polls twice, and drops the first.
    let m = pair(l, port);
    arm(m, key(30, 1));
    arm(m, key(31, 1));
    http::ring_disarm(r, key(30, 1), SLOT_BITS);
    poke(m);
    show("armed again under slot 31", collect(r, 100));
    close(m);

    // A socket readable after its disarm reports nothing, and once armed
    // again, its new key; an fd closed and reused, only the new socket's key.
    let e = pair(l, port);
    arm(e, key(22, 1));
    http::ring_disarm(r, key(22, 1), ~0);
    poke(e);
    show("readable after its disarm", collect(r, 100));
    arm(e, key(23, 1));
    show("armed again", collect(r, 100));
    arm(e, key(24, 1));
    http::ring_disarm(r, key(24, 1), ~0);
    let fd = e.c;
    close(e);
    // Unix gives the lowest fd free: e.c's, which was made first.
    let f = pair(l, port);
    assert(f.c == fd);
    arm(f, key(25, 1));
    poke(f);
    show("its fd reused", collect(r, 100));
    close(f);

    // Sockets hung up while armed, with no disarm: hangup stops watching
    // each. The socket that reuses the fd reports only its own key, also
    // once the old socket's peer closes; with no reuse, nothing comes. A
    // poll already in the kernel holds its socket open: the hangup cancels
    // it, so the peer sees the close at the next wait. Of two sockets armed
    // for one key, the other still wakes it, once.
    let h = pair(l, port);
    arm(h, key(26, 1));
    hangup(h.c);
    let j = pair(l, port);
    assert(j.c == h.c);
    arm(j, key(27, 1));
    poke(j);
    show("hung up while armed, its fd reused", collect(r, 100));
    http::net_close(h.s);
    show("then", collect(r, 100));
    close(j);
    let n = pair(l, port);
    arm(n, key(28, 1));
    hangup(n.c);
    show("hung up while armed", collect(r, 100));
    http::net_close(n.s);
    let q = pair(l, port);
    arm(q, key(29, 1));
    assert(collect(r, 20).len == 0);
    hangup(q.c);
    show("hung up while polling", collect(r, 100));
    var one: u8[4] = [0; 4];
    print("its peer sees the close: ", http::net_poll(q.s, http::EPOLLIN, 1000) > 0 && http::net_recv(q.s, one) == 0);
    http::net_close(q.s);
    let a2 = pair(l, port);
    let b2 = pair(l, port);
    arm(a2, key(32, 1));
    arm(b2, key(32, 1));
    hangup(a2.c);
    poke(b2);
    show("one of two hung up", collect(r, 100));
    http::net_close(a2.s);
    close(b2);

    // A completion read after its socket's hangup: io_uring drops it, and
    // the emulation still gives its key, as readiness already read.
    let c2 = pair(l, port);
    arm(c2, key(33, 1));
    poke(c2);
    let rb = held(r, 1);
    hangup(c2.c);
    let k2 = http::ring_socket(r, rb[0]);
    print("read after its hangup: none or its key: ", k2 == 0 || k2 == key(33, 1));
    show("then", collect(r, 100));
    http::net_close(c2.s);

    // One fd's arms ended every way: disarmed polling, reported and read,
    // reported and disarmed before it's read, and two at once, one disarmed
    // (on io_uring; the emulation moves its record to the second). A hangup
    // of a socket never armed leaves another socket's arm. Then the fd,
    // armed twice and polling, is hung up: the hangup cancels both polls.
    let d = pair(l, port);
    let o = pair(l, port);
    arm(o, key(34, 1));
    arm(d, key(35, 1));
    http::ring_disarm(r, key(35, 1), ~0);
    arm(d, key(35, 2));
    poke(d);
    show("one fd's arms", collect(r, 100));
    arm(d, key(35, 3));
    let rd = held(r, 1);
    http::ring_disarm(r, key(35, 3), ~0);
    print("reported, disarmed, read: ", http::ring_socket(r, rd[0]));
    arm(d, key(35, 4));
    arm(d, key(36, 1));
    http::ring_disarm(r, key(35, 4), SLOT_BITS);
    show("armed twice, one disarmed", collect(r, 100));
    var drain: u8[8] = [0; 8];
    assert(http::net_recv(d.c, drain) == 1);
    let spare = pair(l, port);
    hangup(spare.c);
    http::net_close(spare.s);
    poke(o);
    show("a hangup with none armed, then another socket", collect(r, 100));
    arm(d, key(35, 5));
    arm(d, key(37, 1));
    assert(collect(r, 20).len == 0);
    hangup(d.c);
    show("then its fd hung up while polling twice", collect(r, 100));
    print("its peer sees the close: ", http::net_poll(d.s, http::EPOLLIN, 1000) > 0 && http::net_recv(d.s, drain) == 0);
    http::net_close(d.s);
    close(o);

    // A completion read after its slot's disarm, as a connection closes
    // between: ring_socket gives 0.
    let g = pair(l, port);
    arm(g, key(40, 1));
    poke(g);
    var bufs = held(r, 1);
    http::ring_disarm(r, key(40, 2), SLOT_BITS);
    print("read after its slot's disarm: ", http::ring_socket(r, bufs[0]));
    show("then", collect(r, 100));

    // Armed again under another key before its completion is read: the
    // completion gives the old key, and the socket, still readable, the new.
    arm(g, key(41, 1));
    bufs = held(r, 1);
    arm(g, key(42, 1));
    print("armed again before its completion is read: slot ", http::ring_socket(r, bufs[0]) >> 44);
    show("then", collect(r, 100));
    close(g);

    // At the end, sockets polling and one reported, unread, go with the ring.
    var last: Pair[>..] = [];
    for i in 3 {
        last.push(pair(l, port));
        arm(last[i], key(50 + i, 1));
    }
    poke(last[0]);
    bufs = held(r, 1);
    http::ring_destroy(r);
    for p in last { close(p); }
}

// The bufs of the next n socket completions, which stay unread.
fn held(r: i64, n: i64) -> i32[>..] {
    var bufs: i32[>..]              = [];
    var out:  http::Completion[>..] = [];
    out.resize(8, http::Completion { tag: 0, res: 0, buf: 0, more: false, send: false });
    for i in 200 {
        let got = http::ring_wait(r, out, 20000, 0);
        assert(got >= 0);
        for c in out[..got] { if c.tag == TAG { bufs.push(c.buf); } }
        if bufs.len >= n { break; }
    }
    assert(bufs.len == n);
    return bufs;
}

// The table doubles while records are reported, unread, and stale, their
// cancels or completions still to come: each reads as it should after.
fn grow(l: i32, port: i32, flags: i32) {
    let r = http::ring_create(256, 16, 4096, flags);
    assert(r > 0);
    http::ring_bind(r, TAG);
    var ps: Pair[>..] = [];
    for i in 15 {
        ps.push(pair(l, port));
        arm(ps[i], key(i, 1));
    }
    for i in 5 { poke(ps[i]); }
    let bufs = held(r, 5);
    // Slot 0's reported, and 5 to 9 polling: stale on io_uring till their
    // cancels come, and slot 0's on both.
    for i in 10 { if i == 0 || i >= 5 { http::ring_disarm(r, key(i, 1), ~0); } }
    for i in 15..50 {
        ps.push(pair(l, port));
        arm(ps[i], key(i, 1));
    }
    var reported: u64[>..] = [];
    for b in bufs { reported.push(http::ring_socket(r, b)); }
    show("grown: the reported", reported);
    for i in 5..50 { poke(ps[i]); }
    let got = collect(r, 100);
    var right = got.len == 40;
    for k in got {
        let i = (k >> 44) as i64;
        if i < 10 || i >= 50 || k != key(i, 1) { right = false; }
    }
    print("grown: ", got.len, " of 40 polling reported, each its own key: ", right);
    http::ring_destroy(r);
    for p in ps { close(p); }
}

struct WaitingConn { fd: i32, state: u8, tls: i32 = -1, x: http::Exchange<bool> }

// An upgraded exchange that waits on a socket, and at BODY, past its limit
// and before its TIMEOUT, finds no room in wait_on: the socket is disarmed
// there, so its readiness wakes nothing, even when the handler then starts
// another wait in the same call (again), on another socket with a reply
// address of its own, which stay armed and live while the old reply's is
// stale.
fn overdue(l: i32, port: i32, flags: i32, again: bool) {
    let r = http::ring_create(256, 16, 4096, flags);
    assert(r > 0);
    http::ring_bind(r, TAG);
    let box, err = http::mail_open(2, 8, 0, 2 * 2, http::KEY_SHIFT);
    assert(err.code == 0);
    http::timer_reset(http::wait_timers, 1);
    let p = pair(l, port);
    let q = pair(l, port);
    var old_reply = http::MailAddress { .. };
    var new_reply = http::MailAddress { .. };
    var c = WaitingConn { fd: 1, state: http::OPEN, .. };
    c.x.stream.later = http::address(box, http::later_base(1));
    fn proxy(ev: http::Event, st: bool&, out: http::Reply) {
        if ev.kind == http::REQUEST {
            http::upgrade(out, "echo");
            old_reply = http::later_reply(out, 0);
            assert(http::wait_socket(out, http::Socket { fd: p.c }, http::READABLE, 0).code == 0);
        } else if ev.kind == http::BODY {
            http::wait_on(out);
            assert(!out.stream.waiting);
            if again {
                new_reply = http::later_reply(out, 1000);
                assert(http::wait_socket(out, http::Socket { fd: q.c }, http::READABLE, 1000).code == 0);
            }
        }
    }
    fn go_on(used: bool) -> bool { true }
    let nothing = http::Request { .. };
    let none = http::Event { kind: http::NO_EVENT, req: nothing, .. };
    let cfg = http::Config { .. };
    let fresh = false;
    var out:   u8[>..] = [];
    var input: u8[>..] = [];
    input.append("GET /up HTTP/1.1\r\nHost: x\r\nConnection: Upgrade\r\nUpgrade: echo\r\n\r\n");
    http::answer(c, input, input.len, out, "", cfg, fresh, false, 0, none, proxy, go_on) { false };
    assert(c.x.stream.waiting);
    sleep_ms(2);
    input.clear();
    input.append("ping");
    http::answer(c, input, input.len, out, "", cfg, fresh, false, 0, none, proxy, go_on) { false };
    poke(p);
    if again { poke(q); }
    show(if again { "then another wait in the call, on another socket" } else { "an overdue wait_on's socket" },
         collect(r, 100));
    print("the old reply address stale: ", !http::mail_live(old_reply));
    if again { print("the new one live: ", http::mail_live(new_reply)); }
    http::abandon(c) { ev, st, out => };
    close(p);
    close(q);
    http::mail_close(box);
    http::ring_destroy(r);
}

fn main() {
    let a, ok = http::address("127.0.0.1");
    assert(ok);
    let l = http::net_listen(a.ip, 0, 1024, 0);
    assert(l >= 0);
    let port = http::net_port(l);
    print("ring");
    grow(l, port, 0);
    run(l, port, 0);
    overdue(l, port, 0, false);
    overdue(l, port, 0, true);
    print("emulated");
    grow(l, port, http::RING_EMULATE);
    run(l, port, http::RING_EMULATE);
    overdue(l, port, http::RING_EMULATE, false);
    overdue(l, port, http::RING_EMULATE, true);
    http::net_close(l);
}
